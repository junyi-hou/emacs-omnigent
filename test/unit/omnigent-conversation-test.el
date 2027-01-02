;;; omnigent-conversation-test.el --- Conversation checks -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'omnigent)

(ert-deftest omnigent-conversation-navigate-prompts ()
  "Count only speaker headings and preserve point on a failed jump."
  (with-temp-buffer
    (insert
     (propertize "You:\n" 'omnigent-conversation-heading t)
     "Example:\nYou:\n"
     (propertize "Agent:\n" 'omnigent-conversation-heading t)
     "Answer\n> ")
    (omnigent-conversation-previous-prompt 2)
    (should (= (point) (point-min)))
    (omnigent-conversation-next-prompt 1)
    (should (looking-at "Agent:"))
    (let ((start (point)))
      (should-error
       (omnigent-conversation-previous-prompt 2)
       :type 'user-error)
      (should (= start (point)))
      (forward-char 2)
      (omnigent-conversation-next-prompt -1)
      (should (= start (point))))))

(ert-deftest omnigent-conversation-mermaid ()
  "Render only complete assistant diagrams and reuse their bytes."
  (with-temp-buffer
    (let
        ((source
          "Before\n\n```mermaid\ngraph TD\nA-->B\n```\n\nAfter\n```mermaid\nunfinished")
         calls)
      (insert source)
      (cl-letf (((symbol-function
                  'omnigent-conversation--mermaid-render)
                 (lambda (key)
                   (push key calls)
                   (puthash key "png" omnigent-conversation--images)))
                ((symbol-function
                  'omnigent-conversation--image-create)
                 (lambda (bytes _width) (list 'image bytes))))
        (omnigent-conversation--markdown-apply
         (point-min) (point-max) t)
        (should-not calls)
        (put-text-property
         (point-min) (point-max) 'omnigent-assistant-message t)
        (dotimes (_ 2)
          (omnigent-conversation--markdown-apply
           (point-min) (point-max) t))
        (should (equal calls '((mermaid . "graph TD\nA-->B\n"))))
        (should (equal source (buffer-string)))
        (goto-char (point-min))
        (search-forward "```mermaid")
        (should
         (equal (get-text-property (point) 'display) '(image "png")))
        (should-not (get-text-property (point) 'invisible))
        (search-forward "After")
        (should-not (get-text-property (point) 'display))))))

(ert-deftest omnigent-conversation-image-fallback ()
  "Keep labels for assistant images that Emacs cannot display."
  (with-temp-buffer
    (cl-letf (((symbol-function 'display-images-p)
               (lambda (&rest _) t)))
      (omnigent-conversation--insert-message-body
       "response-image"
       '((type . "message")
         (role . "assistant")
         (content
          .
          [((type . "input_image")
            (image_url . "data:image/png;base64,invalid!"))
           ((type . "output_image")
            (filename . "remote.png")
            (image_url . "https://example.invalid/remote.png"))]))))
    (should (equal (buffer-string) "[Image]\n[remote.png]\n\n"))
    (should-not (next-button (point-min)))
    (should-not
     (text-property-not-all (point-min) (point-max) 'display nil))))

(ert-deftest omnigent-conversation-opens-workspace-images ()
  "Open an embedded image through the workspace API from its image or label."
  (dolist (graphical '(nil t))
    (with-temp-buffer
      (setq-local omnigent-conversation-session-id "image-session")
      (setq-local omnigent-conversation--workspace-context
                  '((workspace . "/workspace")))
      (let (request)
        (cl-letf (((symbol-function 'display-images-p)
                   (lambda () graphical))
                  ((symbol-function 'create-image)
                   (lambda (&rest _) '(image :type png)))
                  ((symbol-function 'omnigent-workspace-read-file)
                   (lambda (session path _callback)
                     (setq request (list session path)))))
          (omnigent-conversation--insert-message-image
           '((filename . "/workspace/screenshots/test image.png")
             (image_url . "data:image/png;base64,iVBORw0KGgo=")))
          (goto-char (point-min))
          (should
           (equal
            (get-text-property (point) 'display)
            (and graphical '(image :type png))))
          (should (button-at (point)))
          (push-button (point))
          (should
           (equal
            request
            '("image-session" "screenshots/test image.png"))))))))

(ert-deftest omnigent-conversation-title-tracks-stream-updates ()
  "Rename an open conversation when its title changes."
  (let ((omnigent-sessions--buffers nil)
        (omnigent-sessions
         '(((id . "session-title") (title . "Before"))))
        event)
    (cl-letf (((symbol-function 'omnigent-transport--send-request)
               #'ignore)
              ((symbol-function
                'omnigent-transport-start-session-stream)
               (lambda (_id on-event &rest _callbacks)
                 (setq event on-event)
                 'stream))
              ((symbol-function
                'omnigent-transport-stop-session-stream)
               #'ignore))
      (unwind-protect
          (progn
            (omnigent-conversation-open "session-title" "Before")
            (let ((buffer (current-buffer)))
              (unwind-protect
                  (progn
                    (omnigent-conversation--snapshot
                     200
                     '((items . [])
                       (pending_inputs . [])
                       (pending_elicitations . [])))
                    (funcall event
                             "session.title"
                             '((title . "After")))
                    (should
                     (equal
                      (buffer-name buffer)
                      "*omnigent: After [session-t]*"))
                    (omnigent-sessions--frame
                     '((type . "changed")
                       (items
                        .
                        [((id . "session-title")
                          (title . "From update"))])))
                    (should
                     (equal
                      (buffer-name buffer)
                      "*omnigent: From update [session-t]*")))
                (kill-buffer buffer))))))))

(ert-deftest omnigent-conversation-home-directory-with-late-workspace
    ()
  "Keep the local home directory when remote workspace metadata arrives."
  (let ((omnigent-host-address-function
         (lambda (_) (ert-fail "Unexpected workspace host lookup")))
        (omnigent-sessions
         '(((id . "home-directory") (host_id . "runner"))))
        (omnigent-sessions--buffers nil)
        (default-directory "/ssh:runner.example:/caller/")
        buffer)
    (cl-letf (((symbol-function 'omnigent--conversation-connect)
               #'ignore)
              ((symbol-function 'omnigent-sessions-refresh-children)
               #'ignore)
              ((symbol-function
                'hack-dir-local-variables-non-file-buffer)
               (lambda ()
                 (ert-fail "Unexpected directory-local lookup"))))
      (unwind-protect
          (progn
            (setq buffer
                  (omnigent--conversation-buffer
                   "home-directory" nil))
            (with-current-buffer buffer
              (should
               (equal default-directory (expand-file-name "~/")))
              (omnigent-sessions--frame
               '((type . "changed")
                 (items
                  .
                  [((id . "home-directory")
                    (host_id . "runner")
                    (workspace . "/workspace"))])))
              (should
               (equal default-directory (expand-file-name "~/"))))
            (should
             (eq
              buffer
              (omnigent--conversation-buffer "home-directory" nil)))
            (should
             (equal
              (buffer-local-value
               'default-directory buffer)
              (expand-file-name "~/"))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(ert-deftest omnigent-diff-attach-comments-while-conversation-loads ()
  "Attach review comments to a local draft before the first snapshot."
  (let* ((revision '("https://example.org/pr/1" "base" "head"))
         (comments
          '(((id . "one")
             (path . "demo")
             (body . "Review this line.")
             (anchor_metadata (line . 2) (side . "RIGHT")))
            ((id . "two")
             (path . "demo")
             (body . "Rename this variable.")
             (anchor_metadata (line . 5) (side . "RIGHT")))))
         (omnigent-sessions--buffers nil)
         conversation)
    (cl-letf (((symbol-function 'omnigent-diff--review-supported)
               (lambda (callback) (funcall callback)))
              ((symbol-function 'omnigent-diff--list-comments)
               (lambda (_id _url callback)
                 (funcall callback comments)))
              ((symbol-function 'completing-read-multiple)
               (lambda (&rest _)
                 (ert-fail "Unexpected comment prompt")))
              ((symbol-function
                'omnigent-transport-start-session-stream)
               #'ignore)
              ((symbol-function 'omnigent-sessions-refresh-children)
               #'ignore))
      (save-window-excursion
        (unwind-protect
            (with-temp-buffer
              (omnigent-diff-mode)
              (setq
               omnigent--workspace-id "session"
               omnigent-diff--revision revision)
              (omnigent-diff-attach-comments)
              (setq conversation (omnigent-sessions-buffer "session"))
              (with-current-buffer conversation
                (should omnigent-conversation--loading)
                (should-not buffer-read-only)
                (dolist (comment comments)
                  (should
                   (string-search
                    (omnigent-diff--snapshot
                     comment)
                    (buffer-string))))))
          (when (buffer-live-p conversation)
            (kill-buffer conversation)))))))

(ert-deftest omnigent-conversation-snapshot-stream-and-draft ()
  "Reconcile snapshot and stream items while keeping the editable composer."
  (let (event
        snapshot
        stopped
        callback
        (omnigent-sessions--buffers nil))
    (cl-letf (((symbol-function 'omnigent-transport--send-request)
               #'ignore)
              ((symbol-function
                'omnigent-transport-start-session-stream)
               (lambda (_id
                        on-event
                        on-snapshot
                        &optional
                        _error
                        on-connect
                        on-state
                        _skip-history
                        _retry-predicate)
                 (setq
                  event on-event
                  snapshot on-snapshot)
                 (funcall on-connect)
                 (funcall on-state 'connected)
                 'stream))
              ((symbol-function
                'omnigent-transport-stop-session-stream)
               (lambda (stream) (setq stopped stream)))
              ((symbol-function
                'omnigent-transport-post-session-event)
               (lambda (_id _data cb) (setq callback cb))))
      (save-window-excursion
        (omnigent-conversation-open "session-1")
        (let ((buffer (current-buffer)))
          (unwind-protect
              (progn
                (should-not buffer-read-only)
                (insert "draft")
                (funcall event
                         "response.output_item.done"
                         '((item
                            .
                            ((id . "a")
                             (type . "message")
                             (data
                              .
                              ((role . "assistant")
                               (content . "hello")))))))
                (funcall snapshot
                         200
                         '((items
                            .
                            [((id . "a")
                              (type . "message")
                              (data
                               .
                               ((role . "assistant")
                                (content
                                 .
                                 [((type . "output_text")
                                   (text . "hello"))]))))])
                           (pending_inputs . [])
                           (pending_elicitations . [])))
                (should
                 (equal
                  (buffer-substring-no-properties
                   omnigent-conversation--prompt-start (point-max))
                  "draft"))
                (should (equal omnigent-conversation--order '("a")))
                (let ((item
                       (gethash "a" omnigent-conversation--items)))
                  (should (equal (alist-get 'role item) "assistant"))
                  (should
                   (equal
                    (omnigent-conversation--text item) "hello")))
                (omnigent-conversation-send)
                (funcall callback 500 nil)
                (should (string-suffix-p "draft" (buffer-string)))
                (omnigent-conversation-send)
                (funcall callback 202 nil)
                (should-not
                 (string-suffix-p "draft" (buffer-string))))
            (kill-buffer buffer)))
        (should (eq stopped 'stream))
        (should-not omnigent-sessions--buffers)))))

(ert-deftest omnigent-conversation-elicitations-reconcile-snapshot ()
  (with-temp-buffer
    (setq
     omnigent-conversation--items (make-hash-table :test 'equal)
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal)
     omnigent-conversation--loading t)
    (omnigent-conversation--event
     "response.elicitation_resolved" '((elicitation_id . "old")))
    (omnigent-conversation--event
     "response.elicitation_request" '((elicitation_id . "new")))
    (omnigent-conversation--snapshot
     200
     '((pending_elicitations . [((elicitation_id . "old"))])
       (items . [])
       (pending_inputs . [])))
    (should-not (gethash "old" omnigent-conversation--elicitations))
    (should (gethash "new" omnigent-conversation--elicitations))))

(ert-deftest omnigent-conversation-elicitation-drafts-and-change-hook
    ()
  (with-temp-buffer
    (setq
     omnigent-conversation--items (make-hash-table :test 'equal)
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal))
    (let ((changes 0))
      (add-hook 'omnigent-conversation-elicitation-change-hook
                (lambda () (cl-incf changes))
                nil
                t)
      (omnigent-conversation--event
       "response.elicitation_request" '((elicitation_id . "keep")))
      (should (= changes 1))
      (let ((draft (omnigent-conversation-elicitation-draft "keep")))
        (puthash "answer" "draft" draft)
        (omnigent-conversation-elicitation-set-draft "keep" draft))
      (should (= changes 2))
      (omnigent-conversation--event
       "response.elicitation_request" '((elicitation_id . "stale")))
      (setq omnigent-conversation--loading t)
      (omnigent-conversation--snapshot
       200
       '((pending_elicitations . [((elicitation_id . "keep"))])
         (items . [])
         (pending_inputs . [])))
      (should (= changes 4))
      (should
       (equal
        (gethash
         "answer" (omnigent-conversation-elicitation-draft "keep"))
        "draft"))
      (should-not
       (gethash "stale" omnigent-conversation--elicitation-drafts))
      (omnigent-conversation--event
       "response.elicitation_resolved" '((elicitation_id . "keep")))
      (should (= changes 5))
      (should-not
       (gethash "keep" omnigent-conversation--elicitation-drafts)))))

(ert-deftest omnigent-conversation-elicitation-submit-after-failure ()
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (required . ["name"])
           (properties
            . ((name . ((type . "string") (minLength . 2)))))))))))
    (should (omnigent-conversation-elicitation-validate "id"))
    (let ((draft (omnigent-conversation-elicitation-draft "id"))
          cb
          payload
          (changes 0))
      (add-hook 'omnigent-conversation-elicitation-change-hook
                (lambda () (cl-incf changes))
                nil
                t)
      (puthash "name" "ok" draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path callback data)
                   (setq
                    cb callback
                    payload data))))
        (omnigent-conversation-elicitation-submit "id" 'accept nil)
        (should (= changes 2))
        (should (omnigent-conversation-elicitation-submitting-p "id"))
        (should
         (equal
          (gethash
           "name" (alist-get "content" payload nil nil #'equal))
          "ok"))
        (funcall cb 500 nil)
        (should (= changes 3))
        (should (gethash "id" omnigent-conversation--elicitations))
        (should
         (equal
          (gethash
           "name" (omnigent-conversation-elicitation-draft "id"))
          "ok"))
        (omnigent-conversation-elicitation-submit "id" 'accept nil)
        (funcall cb 202 nil)
        (should (= changes 5))
        (should-not
         (gethash "id" omnigent-conversation--elicitations))
        (should-not
         (gethash "id" omnigent-conversation--elicitation-drafts))
        ;; A resolution event after the response must also be harmless.
        (omnigent-conversation--event
         "response.elicitation_resolved"
         '((elicitation_id . "id")))))))

(ert-deftest omnigent-conversation-elicitation-submit-guards ()
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (required . ["name"])
           (properties . ((name . ((type . "string")))))))))))
    (let (callback
          (requests 0))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path cb _data)
                   (cl-incf requests)
                   (setq callback cb))))
        (should-error
         (omnigent-conversation-elicitation-submit "id" 'accept nil)
         :type 'user-error)
        (should (= requests 0))
        ;; Decline does not require a valid draft.
        (omnigent-conversation-elicitation-submit "id" 'decline nil)
        (should-error
         (omnigent-conversation-elicitation-submit "id" 'cancel nil)
         :type 'user-error)
        (should (= requests 1))
        ;; Resolution may arrive before the HTTP response.
        (omnigent-conversation--event
         "response.elicitation_resolved" '((elicitation_id . "id")))
        (funcall callback 202 nil)
        (should-not
         (omnigent-conversation-elicitation-submitting-p "id"))
        (should-not
         (gethash "id" omnigent-conversation--elicitations))))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")))
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id &rest _)
                 (error "Transport failed"))))
      (should-error
       (omnigent-conversation-elicitation-submit "id" 'cancel nil))
      (should-not
       (omnigent-conversation-elicitation-submitting-p "id"))
      (should (gethash "id" omnigent-conversation--elicitations)))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "external")
       (params . ((url . "https://example.test/")))))
    (should-error
     (omnigent-conversation-elicitation-submit
      "external" 'decline nil)
     :type 'user-error)))

(ert-deftest omnigent-conversation-elicitation-submit-wire-format ()
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session /"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id / malformed")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (properties
            . ((answer . ((type . ["boolean" "null"])))))))))))
    (let ((draft
           (omnigent-conversation-elicitation-draft
            "id / malformed")))
      (puthash "answer" :json-false draft)
      (omnigent-conversation-elicitation-set-draft
       "id / malformed" draft))
    (cl-letf
        (((symbol-function 'url-retrieve)
          (lambda (url _callback _args &rest _)
            (should
             (string-suffix-p
              "/v1/sessions/session%20%2F/elicitations/id%20%2F%20malformed/resolve"
              url))
            (should (equal url-request-method "POST"))
            (let* ((body
                    (json-parse-string
                     url-request-data
                     :object-type 'hash-table
                     :null-object
                     :null
                     :false-object
                     :json-false))
                   (content (gethash "content" body)))
              (should (equal (gethash "action" body) "accept"))
              (should (eq (gethash "answer" content) :json-false))))))
      (omnigent-conversation-elicitation-submit
       "id / malformed" 'accept nil))))

(ert-deftest
    omnigent-conversation-elicitation-validation-and-json-values
    ()
  "Validate defaults, false, null, constraints, and unsupported keywords."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (required . ["enabled" "choice"])
           (properties
            .
            ((enabled
              .
              ((type . "boolean") (default . :json-false)))
             (choice
              . ((type . ["string" "null"]) (enum . ["yes" nil])))
             (count
              . ((type . "integer") (minimum . 1) (maximum . 3)))
             (name
              .
              ((type . "string")
               (minLength . 2)
               (maxLength . 4)))))))))))
    (let ((draft (omnigent-conversation-elicitation-draft "id"))
          payload)
      (should (eq (gethash "enabled" draft) :json-false))
      (should
       (assoc
        "choice" (omnigent-conversation-elicitation-validate "id")))
      (puthash "choice" :null draft)
      (puthash "count" 4 draft)
      (puthash "name" "x" draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (should
       (assoc
        "count" (omnigent-conversation-elicitation-validate "id")))
      (should
       (assoc
        "name" (omnigent-conversation-elicitation-validate "id")))
      (puthash "count" 2 draft)
      (puthash "name" "ok" draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (should-not (omnigent-conversation-elicitation-validate "id"))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path _callback data)
                   (setq payload data))))
        (omnigent-conversation-elicitation-submit "id" 'accept nil))
      (let* ((encoded (json-encode payload))
             (content
              (gethash
               "content"
               (json-parse-string
                encoded
                :object-type 'hash-table
                :null-object
                :null
                :false-object
                :json-false))))
        (should (eq (gethash "enabled" content) :json-false))
        (should (eq (gethash "choice" content) :null)))
      (omnigent-conversation--elicitation-put
       '((elicitation_id . "other")
         (params
          .
          ((requestedSchema
            .
            ((type . "object")
             (properties
              . ((name . ((type . "string") (pattern . "x")))))))))))
      (should
       (assoc
        "name" (omnigent-conversation-elicitation-validate "other")))
      (should-error
       (omnigent-conversation-elicitation-submit "other" 'accept nil)
       :type 'user-error))))

(ert-deftest
    omnigent-conversation-elicitation-titled-and-multi-choices
    ()
  "Label titled choices and validate multiple selections and empty values."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (should
     (equal
      (omnigent-conversation--schema-choices
       '((oneOf
          .
          [((const . "prod") (title . "Production"))
           ((const . "") (title . "None"))])))
      '(("prod" . "Production") ("" . "None"))))
    (should
     (equal
      (omnigent-conversation--schema-choices
       '((enum . ["a" "b"]) (enumNames . ["Alpha"])))
      '(("a" . "Alpha") ("b" . "b"))))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")
       (params
        .
        ((requestedSchema
          .
          ((type . "object")
           (required . ["env" "regions"])
           (properties
            .
            ((env
              .
              ((type . "string")
               (oneOf
                .
                [((const . "prod") (title . "Production"))
                 ((const . "") (title . "None"))])))
             (regions
              .
              ((type . "array")
               (minItems . 1) (maxItems . 2)
               (items
                .
                ((anyOf
                  .
                  [((const . "us") (title . "US"))
                   ((const . "eu") (title . "EU"))
                   ((const . "ap") (title . "Asia"))])))
               (default . ["us"])))
             (count . ((type . "integer")))))))))))
    (let ((draft (omnigent-conversation-elicitation-draft "id"))
          payload)
      (should (equal (gethash "regions" draft) ["us"]))
      (puthash "env" "staging" draft)
      (puthash "regions" ["us" "eu" "ap"] draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (let ((errors
             (omnigent-conversation-elicitation-validate "id")))
        (should (assoc "env" errors))
        (should (assoc "regions" errors)))
      (puthash "regions" ["us" "mars"] draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (should
       (assoc
        "regions" (omnigent-conversation-elicitation-validate "id")))
      ;; An explicit empty choice and zero are answers, not omissions.
      (puthash "env" "" draft)
      (puthash "regions" ["eu"] draft)
      (puthash "count" 0 draft)
      (omnigent-conversation-elicitation-set-draft "id" draft)
      (should-not (omnigent-conversation-elicitation-validate "id"))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path _callback data)
                   (setq payload data))))
        (omnigent-conversation-elicitation-submit "id" 'accept nil))
      (let ((content
             (gethash
              "content"
              (json-parse-string
               (json-encode payload)
               :object-type 'hash-table))))
        (should (equal (gethash "env" content) ""))
        (should (equal (gethash "regions" content) ["eu"]))
        (should (equal (gethash "count" content) 0))))))

(ert-deftest omnigent-conversation-elicitation-mcp-url-consent ()
  "Send Claude MCP link consent without content; keep other URLs link-only."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (should-not
     (omnigent-conversation-mcp-url-consent-p
      '((policy_name . "claude_native_mcp_elicitation")
        (url . "file:///etc/passwd"))))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "link")
       (params
        .
        ((mode . "url")
         (policy_name . "claude_sdk_mcp_elicitation")
         (url . "https://example.test/authorize")))))
    (let (payload)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path _callback data)
                   (setq payload data))))
        (omnigent-conversation-elicitation-submit "link" 'accept nil))
      (should (equal payload '(("action" . "accept")))))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "other")
       (params
        . ((mode . "url") (url . "https://example.test/authorize")))))
    (should-error
     (omnigent-conversation-elicitation-submit "other" 'accept nil)
     :type 'user-error)))

(ert-deftest omnigent-conversation-send-preserves-edits-while-pending
    ()
  "Only clear the submitted prefix; reject concurrent and empty sends."
  (dolist (case
           '(("draft appended" 202 " appended")
             ("replacement" 202 "replacement")
             ("draft appended" 500 "draft appended")))
    (pcase-let ((`(,edited ,status ,remaining) case))
      (with-temp-buffer
        (setq
         omnigent-conversation-session-id "session"
         omnigent-conversation--prompt-start (copy-marker (point-min)))
        (insert "draft")
        (let (callback
              payload
              (requests 0))
          (cl-letf (((symbol-function
                      'omnigent-transport-post-session-event)
                     (lambda (id data cb)
                       (should (equal id "session"))
                       (cl-incf requests)
                       (setq
                        callback cb
                        payload data))))
            (omnigent-conversation-send)
            (should omnigent-conversation--sending)
            (should
             (equal
              payload
              '(("type" . "message")
                ("data" .
                 (("role" . "user")
                  ("content" .
                   [(("type" . "input_text")
                     ("text" . "draft"))]))))))
            (should-error
             (omnigent-conversation-send)
             :type 'user-error)
            (should (= requests 1))
            (erase-buffer)
            (insert edited)
            (funcall callback status nil)
            (should-not omnigent-conversation--sending)
            (should (equal (buffer-string) remaining))
            (erase-buffer)
            (insert " \n\t")
            (should-error
             (omnigent-conversation-send)
             :type 'user-error)
            (should-not omnigent-conversation--sending)
            (should (= requests 1))))))))

(ert-deftest omnigent-conversation-managed-first-message ()
  "Flag the first managed message again after rejection, until accepted."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--managed t
     omnigent-conversation--prompt-start (copy-marker (point-min)))
    (let (event
          callback)
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id data cb)
                   (setq
                    event data
                    callback cb))))
        (insert "first")
        (omnigent-conversation-send)
        (should
         (eq
          (cdr
           (assoc "initial_message" (cdr (assoc "data" event))))
          t))
        (funcall callback 400 nil)
        (omnigent-conversation-send)
        (should
         (eq
          (cdr
           (assoc "initial_message" (cdr (assoc "data" event))))
          t))
        (funcall callback 202 '((queued . t)))
        (insert "second")
        (omnigent-conversation-send)
        (should-not
         (assoc "initial_message" (cdr (assoc "data" event))))))))

(ert-deftest
    omnigent-conversation-send-recovers-from-synchronous-error
    ()
  "Keep the draft and permit retry if submission throws before a callback."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--prompt-start (copy-marker (point-min)))
    (insert "draft")
    (cl-letf (((symbol-function
                'omnigent-transport-post-session-event)
               (lambda (&rest _) (error "Submission failed"))))
      (should-error (omnigent-conversation-send))
      (should-not omnigent-conversation--sending)
      (should (equal (buffer-string) "draft")))
    (cl-letf (((symbol-function
                'omnigent-transport-post-session-event)
               (lambda (_id _data callback)
                 (funcall callback 202 nil))))
      (omnigent-conversation-send)
      (should-not omnigent-conversation--sending)
      (should (equal (buffer-string) "")))))

(ert-deftest omnigent-conversation-recovery-provisional-overlap ()
  "Drop ambiguous buffered deltas but accept new provisional text until finalization."
  (with-temp-buffer
    (setq
     omnigent-conversation--items (make-hash-table :test 'equal)
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--loading t)
    (omnigent-conversation--event
     "response.output_item.added"
     '((item . ((id . "new") (type . "message") (content . "")))))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((item_id . "new") (delta . "ambiguous")))
    (omnigent-conversation--snapshot
     200
     '((items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "new" omnigent-conversation--items))
      ""))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((item_id . "new") (delta . " live")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "new" omnigent-conversation--items))
      " live"))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item . ((id . "new") (content . "complete")))))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((item_id . "new") (delta . " duplicate")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "new" omnigent-conversation--items))
      "complete"))))

(ert-deftest omnigent-conversation-native-message-reconciles-snapshot
    ()
  "Keep one transcript item when a committed native message overlaps its preview."
  (dolist (snapshot-first '(t nil))
    (with-temp-buffer
      (setq
       omnigent-conversation--items (make-hash-table :test 'equal)
       omnigent-conversation--elicitations (make-hash-table :test 'equal)
       omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal))
      (let ((item
             '((id . "persisted")
               (response_id . "native-response") (type . "message")
               (data
                .
                ((role . "assistant")
                 (content . "Complete reply")
                 (stream_message_id . "preview"))))))
        (omnigent-conversation--snapshot
         200
         `((items
            .
            ,(if snapshot-first
                 (vector item)
               []))
           (active_response_id . "snapshot-response")
           (status . "running")
           (pending_inputs . [])
           (pending_elicitations . [])))
        (omnigent-conversation--event
         "response.output_text.delta"
         '((message_id . "preview")
           (index . 0)
           (delta . "Complete reply")))
        (when snapshot-first
          (should
           (equal omnigent-conversation--order '("persisted"))))
        (omnigent-conversation--event
         "response.output_item.done" `((item . ,item)))
        (omnigent-conversation--event
         "response.output_text.delta"
         '((message_id . "preview")
           (index . 1)
           (delta . "late text")))
        (should (equal omnigent-conversation--order '("persisted")))
        (should
         (equal
          (omnigent-conversation--text
           (gethash "persisted" omnigent-conversation--items))
          "Complete reply"))))))

(ert-deftest omnigent-conversation-history-limit ()
  (with-temp-buffer
    (let ((omnigent-transport-history-limit 2))
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (omnigent-conversation--put-item '((id . "first")))
      (omnigent-conversation--put-item '((id . "second")))
      (omnigent-conversation--put-item
       '((id . "second") (content . "updated")))
      (should
       (equal omnigent-conversation--order '("first" "second")))
      (omnigent-conversation--put-item '((id . "third")))
      (should
       (equal omnigent-conversation--order '("second" "third")))
      (should-not (gethash "first" omnigent-conversation--items))
      (should
       (= (hash-table-count omnigent-conversation--items) 2)))))

(ert-deftest
    omnigent-conversation-accumulates-text-and-reasoning-deltas
    ()
  "Append each supported delta without changing item order or other items."
  (dolist (event
           '("response.output_text.delta"
             "response.reasoning_text.delta"
             "response.reasoning_summary_text.delta"))
    (with-temp-buffer
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (omnigent-conversation--put-item
       (copy-tree '((id . "first")
                    (content . [((type . "text") (text . "start"))]))
                  t))
      (omnigent-conversation--put-item
       '((id . "second") (content . "untouched")))
      (omnigent-conversation--event
       event '((item_id . "first") (delta . " one")))
      (omnigent-conversation--event
       event '((item_id . "first") (delta . " two")))
      (omnigent-conversation--event event '((item_id . "first")))
      (should
       (equal
        (omnigent-conversation--text
         (gethash "first" omnigent-conversation--items))
        "start one two"))
      (should
       (equal
        (omnigent-conversation--text
         (gethash "second" omnigent-conversation--items))
        "untouched"))
      (should
       (equal omnigent-conversation--order '("first" "second"))))))

(ert-deftest omnigent-conversation-streams-idless-response ()
  "Show ID-less chunks immediately, then adopt the final server item ID."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "Hello ")))
    (should (= (length omnigent-conversation--order) 1))
    (should
     (equal
      (omnigent-conversation--text
       (gethash
        (car omnigent-conversation--order)
        omnigent-conversation--items))
      "Hello "))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "world")))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "message-1")
         (response_id . "r1")
         (type . "message")
         (role . "assistant")
         (content . "Hello world")))))
    (should (equal omnigent-conversation--order '("message-1")))
    (should (= (hash-table-count omnigent-conversation--items) 1))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "message-1" omnigent-conversation--items))
      "Hello world"))))

(ert-deftest omnigent-conversation-native-turn-outlives-input-delivery
    ()
  "Render native deltas across independent input-completion and status events."
  (dolist (completion-first '(t nil))
    (with-temp-buffer
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (omnigent-conversation--event
       "response.created" '((response . ((id . "delivery")))))
      (when completion-first
        (omnigent-conversation--event
         "response.completed" '((response . ((id . "delivery"))))))
      (omnigent-conversation--event
       "session.status"
       '((status . "running") (response_id . "native")))
      (omnigent-conversation--event
       "response.reasoning_text.delta" '((delta . "Think")))
      (unless completion-first
        (omnigent-conversation--event
         "response.completed" '((response . ((id . "delivery"))))))
      (omnigent-conversation--event
       "response.output_text.delta"
       '((message_id . "preview") (index . 0) (delta . "Hello ")))
      (let ((item
             (gethash
              (car (last omnigent-conversation--order))
              omnigent-conversation--items)))
        (should (equal (alist-get 'role item) "assistant"))
        (should (equal (omnigent-conversation--text item) "Hello ")))
      (omnigent-conversation--event
       "response.output_text.delta"
       '((message_id . "preview") (index . 1) (delta . "world")))
      (dolist (item
               '(((id . "thought")
                  (response_id . "native")
                  (type . "reasoning")
                  (content . "Think"))
                 ((id . "answer")
                  (response_id . "native")
                  (type . "message")
                  (role . "assistant")
                  (content . "Hello world"))))
        (omnigent-conversation--event
         "response.output_item.done" `((item . ,item))))
      (should
       (equal omnigent-conversation--order '("thought" "answer")))
      (should (= (hash-table-count omnigent-conversation--items) 2))
      (omnigent-conversation--event
       "session.status" '((status . "idle") (response_id . "native")))
      (omnigent-conversation--event
       "response.output_text.delta" '((delta . "late")))
      (should
       (= (hash-table-count omnigent-conversation--items) 2)))))

(ert-deftest
    omnigent-conversation-terminal-status-clears-active-response
    ()
  "Stop the busy animation and clear the active response on terminal status."
  (dolist (status '("idle" "failed"))
    (with-temp-buffer
      (setq omnigent-conversation--busy-overlay
            (make-overlay (point) (point)))
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (add-hook 'omnigent-conversation-change-hook
                #'omnigent-conversation--busy-update
                nil
                t)
      (unwind-protect
          (progn
            (omnigent-conversation--event
             "session.status"
             '((status . "running") (response_id . "native")))
            (omnigent-conversation--event
             "response.reasoning_text.delta" '((delta . "Think")))
            (should
             (equal omnigent-conversation--response-id "native"))
            (should omnigent-conversation--section-id)
            (should (timerp omnigent--indicator-timer))
            (omnigent-conversation--event
             "session.status" `((status . ,status)))
            (should-not omnigent--indicator-timer)
            (should-not omnigent-conversation--response-id)
            (should-not omnigent-conversation--section-id))
        (when omnigent--indicator-timer
          (cancel-timer omnigent--indicator-timer))))))

(ert-deftest omnigent-conversation-idless-sections-reconcile-in-order
    ()
  "Keep reasoning, text, tools, and repeated text in their streamed positions."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.created" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.reasoning_text.delta" '((delta . "Think")))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "Same text")))
    ;; A repeated lifecycle event must not split an existing section.
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "tool")
         (response_id . "r1")
         (type . "function_call")
         (call_id . "call")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "Same text")))
    ;; The first text's final item arrives after tools and another text section.
    (dolist (item
             '(((id . "text-1")
                (response_id . "r1")
                (type . "message")
                (content . "Same text"))
               ((id . "thought")
                (response_id . "r1")
                (type . "reasoning")
                (content . "Think"))
               ((id . "text-2")
                (response_id . "r1")
                (type . "message")
                (content . "Same text"))))
      (omnigent-conversation--event
       "response.output_item.done" `((item . ,item))))
    (should
     (equal
      omnigent-conversation--order
      '("thought" "text-1" "tool" "text-2")))
    (should (= (hash-table-count omnigent-conversation--items) 4))
    (omnigent-conversation--event
     "response.completed" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "late")))
    (should (= (hash-table-count omnigent-conversation--items) 4))
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "r2")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "Next turn")))
    (should (= (hash-table-count omnigent-conversation--items) 5))
    (should
     (equal
      (omnigent-conversation--text
       (gethash
        (car (last omnigent-conversation--order))
        omnigent-conversation--items))
      "Next turn"))))

(ert-deftest omnigent-conversation-delayed-and-repeated-final-items ()
  "Late final items must not close or consume a later text section."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "first")))
    (omnigent-conversation--event
     "response.reasoning_text.delta" '((delta . "think")))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "second")))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "first")
         (response_id . "r1")
         (type . "message")
         (content . "first")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . " part")))
    (should (= (length omnigent-conversation--order) 3))
    (should
     (equal
      (omnigent-conversation--text
       (gethash
        (car (last omnigent-conversation--order))
        omnigent-conversation--items))
      "second part"))
    ;; A repeated final must not consume a new section with identical text.
    (omnigent-conversation--event "response.reasoning.started" nil)
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "first")))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "first")
         (response_id . "r1")
         (type . "message")
         (content . "first")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . " again")))
    (should (= (length omnigent-conversation--order) 4))
    (should
     (equal
      (omnigent-conversation--text
       (gethash
        (car (last omnigent-conversation--order))
        omnigent-conversation--items))
      "first again"))))

(ert-deftest omnigent-conversation-idless-deltas-use-added-items ()
  "Use an identified section when the server announces it before its deltas."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.in_progress" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_item.added"
     (copy-tree
      '((item
         .
         ((id . "message") (type . "message") (content . ""))))))
    (omnigent-conversation--event
     "response.output_text.delta" '((delta . "hello")))
    (should (equal omnigent-conversation--order '("message")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "message" omnigent-conversation--items))
      "hello"))))

(ert-deftest omnigent-conversation-message-id-deltas-use-sections ()
  "Keep Pi message IDs in separate live message sections."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.created" '((response . ((id . "r1")))))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((message_id . "r1:msg:0") (delta . "first")))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((message_id . "r1:msg:1") (delta . "second")))
    (should
     (equal omnigent-conversation--order '("r1:msg:0" "r1:msg:1")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "r1:msg:0" omnigent-conversation--items))
      "first"))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "r1:msg:1" omnigent-conversation--items))
      "second"))))

(ert-deftest
    omnigent-conversation-finalizes-full-preview-with-other-response-id
    ()
  "Replace a full preview when the final item has a different response ID."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "session.status"
     '((status . "running") (response_id . "server-response")))
    (omnigent-conversation--event
     "response.output_text.delta"
     '((message_id . "preview") (index . 0) (delta . "Complete")))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item
        .
        ((id . "persisted")
         (response_id . "native-response")
         (type . "message")
         (role . "assistant")
         (content . "Complete reply")))))
    (should (equal omnigent-conversation--order '("persisted")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "persisted" omnigent-conversation--items))
      "Complete reply"))))

(ert-deftest
    omnigent-conversation-finalizes-native-preview-after-reconnect
    ()
  "Replace a resumed preview when the final item has a different response ID."
  (dolist (message-id '(nil "preview"))
    (with-temp-buffer
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (omnigent-conversation--event
       "response.created"
       '((response . ((id . "snapshot-response")))))
      (omnigent-conversation--event
       "response.output_text.delta"
       '((message_id . "preview")
         (index . 2)
         (delta . "reply suffix")))
      (omnigent-conversation--event
       "response.output_item.done"
       `((message_id . ,message-id)
         (item
          .
          ((id . "persisted")
           (response_id . "native-response")
           (type . "message")
           (content . "Complete reply suffix")))))
      (should (equal omnigent-conversation--order '("persisted")))
      (should
       (equal
        (omnigent-conversation--text
         (gethash "persisted" omnigent-conversation--items))
        "Complete reply suffix")))))

(ert-deftest
    omnigent-conversation-snapshot-and-terminal-events-reset-sections
    ()
  "A snapshot replaces provisional items; terminal events stop accumulation."
  (dolist (terminal
           '("response.completed"
             "response.failed"
             "response.cancelled"
             "response.incomplete"
             "session.interrupted"))
    (with-temp-buffer
      (setq
       omnigent-conversation--items (make-hash-table :test 'equal)
       omnigent-conversation--elicitations (make-hash-table :test 'equal)
       omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal))
      (insert "draft")
      (omnigent-conversation--event
       "response.in_progress" '((response . ((id . "old")))))
      (omnigent-conversation--event
       "response.output_text.delta" '((delta . "discard")))
      (omnigent-conversation--snapshot
       200
       '((active_response_id . "new")
         (items . [])
         (pending_inputs . [])
         (pending_elicitations . [])))
      (omnigent-conversation--event
       "response.output_text.delta" '((delta . "restored turn")))
      (should (= (length omnigent-conversation--order) 1))
      (should
       (equal
        (omnigent-conversation--text
         (gethash
          (car omnigent-conversation--order)
          omnigent-conversation--items))
        "restored turn"))
      (omnigent-conversation--event terminal '((error . "failed")))
      (let ((count (hash-table-count omnigent-conversation--items)))
        (omnigent-conversation--event
         "response.output_text.delta" '((delta . "late")))
        (should
         (= count (hash-table-count omnigent-conversation--items))))
      (should (equal (buffer-string) "draft")))))

(ert-deftest omnigent-conversation-ignores-deltas-without-known-items
    ()
  "Ignore unknown IDs and ID-less deltas without an active response."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (dolist (event
             '("response.output_text.delta"
               "response.reasoning_text.delta"
               "response.reasoning_summary_text.delta"))
      (omnigent-conversation--event
       event '((item_id . "unknown") (delta . "text")))
      (omnigent-conversation--event event '((delta . "text"))))
    (should (= (hash-table-count omnigent-conversation--items) 0))
    (should-not omnigent-conversation--order)))

(ert-deftest
    omnigent-conversation-full-items-replace-without-reordering
    ()
  "Added and done events replace existing items without duplicating IDs."
  (with-temp-buffer
    (setq omnigent-conversation--items (make-hash-table :test 'equal))
    (omnigent-conversation--event
     "response.output_item.added"
     '((item . ((id . "first") (content . "partial")))))
    (omnigent-conversation--event
     "response.output_item.added"
     '((item . ((id . "second") (content . "other")))))
    (dolist (event
             '("response.output_item.added"
               "response.output_item.done"))
      (omnigent-conversation--event
       event
       '((item
          .
          ((id . "first")
           (type . "message")
           (data . ((role . "assistant") (content . "complete")))))))
      (should
       (equal omnigent-conversation--order '("first" "second")))
      (should (= (hash-table-count omnigent-conversation--items) 2))
      (let ((item (gethash "first" omnigent-conversation--items)))
        (should (equal (alist-get 'role item) "assistant"))
        (should
         (equal (omnigent-conversation--text item) "complete"))))))

(ert-deftest omnigent-conversation-records-response-errors ()
  "Record both error events, with nested errors or the full event payload."
  (dolist (event '("response.error" "response.failed"))
    (dolist (data
             '(((error . "Runner failed"))
               ((message . "Failure details"))))
      (with-temp-buffer
        (setq omnigent-conversation--items
              (make-hash-table :test 'equal))
        (omnigent-conversation--put-item
         '((id . "message") (content . "keep")))
        (omnigent-conversation--event event data)
        (should (= (hash-table-count omnigent-conversation--items) 2))
        (should (equal (car omnigent-conversation--order) "message"))
        (let* ((id (cadr omnigent-conversation--order))
               (item (gethash id omnigent-conversation--items)))
          (should (string-prefix-p "error-" id))
          (should (equal (alist-get 'type item) "error"))
          (should
           (equal
            (omnigent-conversation--text item)
            (format "%s" (or (alist-get 'error data) data)))))
        (should
         (equal
          (omnigent-conversation--text
           (gethash "message" omnigent-conversation--items))
          "keep"))))))

(ert-deftest omnigent-conversation-interrupt-sends-valid-json ()
  "The interrupt must omit optional data or encode it as an object, not null."
  (with-temp-buffer
    (setq omnigent-conversation-session-id "session")
    (let (sent)
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (id event callback)
                   (should (equal id "session"))
                   (setq sent t)
                   (let ((payload
                          (json-parse-string
                           (json-encode event)
                           :object-type 'hash-table)))
                     (should
                      (equal (gethash "type" payload) "interrupt"))
                     (should
                      (or (eq
                           (gethash "data" payload :absent)
                           :absent)
                          (hash-table-p (gethash "data" payload)))))
                   (funcall callback 202 nil))))
        (omnigent-conversation-interrupt)
        (should sent)))))

(ert-deftest omnigent-conversation-sends-utf8-over-http ()
  "Send ASCII and UTF-8 prompts with auth headers and keep rejected drafts."
  (dolist (case
           '(("x ≥ y → 🚀" 202)
             ("plain ASCII" 202)
             ("keep ≥ this" 403)))
    (pcase-let ((`(,prompt ,status) case))
      (let ((url-proxy-services '(("no_proxy" . ".*")))
            (omnigent-auth-token-function
             (lambda () (string-to-multibyte "test-token")))
            (omnigent-extra-headers
             (list (cons "X-Client" (string-to-multibyte "emacs"))))
            (request "")
            peer
            headers
            body)
        (let*
            ((server
              (make-network-process
               :name "omnigent-test-http"
               :server t
               :host "127.0.0.1"
               :service t
               :family 'ipv4
               :coding 'binary
               :noquery t
               :filter
               (lambda (process chunk)
                 (setq
                  peer process
                  request (concat request chunk))
                 (when (string-match "\r\n\r\n" request)
                   (let* ((end (match-end 0))
                          (head
                           (substring request 0 (match-beginning 0)))
                          (payload (substring request end))
                          (case-fold-search t))
                     (when
                         (and
                          (string-match
                           "\\(?:^\\|\r\n\\)Content-Length: \\([0-9]+\\)"
                           head)
                          (>= (length payload)
                              (string-to-number
                               (match-string 1 head))))
                       (setq
                        headers head
                        body payload)
                       (process-send-string
                        process
                        (format
                         "HTTP/1.1 %d Test\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                         status))))))))
             (omnigent-server-url
              (format "http://127.0.0.1:%d"
                      (process-contact server :service))))
          (unwind-protect
              (with-temp-buffer
                (insert prompt)
                (setq
                 omnigent-conversation-session-id "session"
                 omnigent-conversation--connected t
                 omnigent-conversation--prompt-start (copy-marker (point-min)))
                (omnigent-conversation-send)
                (let ((deadline (+ (float-time) 5)))
                  (while (and omnigent-conversation--sending
                              (< (float-time) deadline))
                    (accept-process-output nil 0.05)))
                (should-not omnigent-conversation--sending)
                (should
                 (string-prefix-p
                  "POST /v1/sessions/session/events HTTP/" headers))
                (should
                 (string-match-p
                  "\r\nAuthorization: Bearer test-token\r\n" headers))
                (should
                 (string-match-p "\r\nX-Client: emacs\r\n" headers))
                (let* ((case-fold-search t)
                       (event
                        (json-parse-string (decode-coding-string
                                            body 'utf-8)
                                           :object-type 'alist))
                       (content
                        (alist-get 'content (alist-get 'data event))))
                  (should
                   (string-match
                    "Content-Length: \\([0-9]+\\)" headers))
                  (should
                   (= (string-to-number (match-string 1 headers))
                      (string-bytes body)))
                  (should
                   (equal (alist-get 'text (aref content 0)) prompt)))
                (should
                 (equal
                  (buffer-string)
                  (if (= status 202)
                      ""
                    prompt))))
            (when (process-live-p peer)
              (delete-process peer))
            (delete-process server)))))))

(ert-deftest
    omnigent-conversation-request-errors-retain-server-details
    ()
  "Show server diagnostics for failed sends and interrupts without losing the draft."
  (with-temp-buffer
    (insert "keep draft")
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--prompt-start (copy-marker (point-min)))
    (let (callback
          messages)
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id _event cb) (setq callback cb)))
                ((symbol-function 'message)
                 (lambda (format-string &rest args)
                   (push
                    (apply #'format format-string args) messages))))
        (omnigent-conversation-send)
        (funcall callback 403 '((detail . "Access denied")))
        (should-not omnigent-conversation--sending)
        (should (equal (buffer-string) "keep draft"))
        (omnigent-conversation-interrupt)
        (funcall callback 403 '((detail . "Access denied")))
        (should
         (equal
          (nreverse messages)
          '("Omnigent send failed: 403 (Access denied)"
            "Omnigent interrupt failed: 403 (Access denied)")))))))

(ert-deftest
    omnigent-conversation-submission-survives-notification-errors
    ()
  "Hook failures must not block dispatch, cleanup, or the completion callback."
  (dolist (status '(202 500))
    (with-temp-buffer
      (setq
       omnigent-conversation-session-id "session"
       omnigent-conversation--elicitations (make-hash-table :test 'equal)
       omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
       omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal)
       omnigent-conversation-elicitation-change-hook (list (lambda () (error "Frontend failed"))))
      (omnigent-conversation--elicitation-put
       '((elicitation_id . "id")))
      (puthash
       "answer" "keep"
       (gethash "id" omnigent-conversation--elicitation-drafts))
      (let (callback
            warnings
            received
            (calls 0)
            (body '((detail . "Server result"))))
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type text &rest _) (push text warnings)))
                  ((symbol-function 'omnigent-transport--request)
                   (lambda (_session-id _method _path cb _data)
                     (setq callback cb))))
          (omnigent-conversation-elicitation-submit
           "id" 'decline
           (lambda (code data)
             (cl-incf calls)
             (setq received (list code data))))
          (should callback)
          (should
           (omnigent-conversation-elicitation-submitting-p "id"))
          (funcall callback status body)
          (should-not
           (omnigent-conversation-elicitation-submitting-p "id"))
          (should (= calls 1))
          (should (equal received (list status body)))
          (should (= (length warnings) 2))
          (should
           (cl-every
            (lambda (text)
              (string-match-p "Frontend failed" text))
            warnings))
          (if (= status 202)
              (should-not
               (gethash "id" omnigent-conversation--elicitations))
            (should
             (gethash "id" omnigent-conversation--elicitations))
            (should
             (equal
              (gethash
               "answer"
               (omnigent-conversation-elicitation-draft "id"))
              "keep"))))))))

(ert-deftest
    omnigent-conversation-submission-setup-failure-keeps-original-error
    ()
  "Clear pending state and retain drafts even if failure notification also fails."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal)
     omnigent-conversation-elicitation-change-hook (list (lambda () (error "Frontend failed"))))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")))
    (cl-letf (((symbol-function 'display-warning) #'ignore)
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id &rest _)
                 (error "Transport failed"))))
      (should
       (equal
        (should-error
         (omnigent-conversation-elicitation-submit "id" 'decline nil))
        '(error "Transport failed")))
      (should-not
       (omnigent-conversation-elicitation-submitting-p "id"))
      (should (gethash "id" omnigent-conversation--elicitations))
      (should
       (gethash "id" omnigent-conversation--elicitation-drafts)))))

(ert-deftest
    omnigent-conversation-submission-consumer-errors-propagate
    ()
  "A completion callback error stays a client error and is not delivered twice."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-submitting (make-hash-table :test 'equal))
    (omnigent-conversation--elicitation-put
     '((elicitation_id . "id")))
    (let (callback
          (calls 0))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method _path cb _data)
                   (setq callback cb))))
        (omnigent-conversation-elicitation-submit
         "id" 'decline
         (lambda (&rest _)
           (cl-incf calls)
           (error "Consumer failed")))
        (should
         (equal
          (should-error (funcall callback 202 nil))
          '(error "Consumer failed")))
        (should (= calls 1))
        (should-not
         (omnigent-conversation-elicitation-submitting-p "id"))))))

(ert-deftest
    omnigent-conversation-recovery-gates-actions-and-reconciles-overlap
    ()
  "Keep drafts editable through a stream drop and reconcile items by ID."
  (let (event
        snapshot
        begin
        state
        (stream (omnigent-transport--make-stream)))
    (cl-letf (((symbol-function
                'omnigent-transport-start-session-stream)
               (lambda (_id
                        on-event
                        on-snapshot
                        _error
                        on-begin
                        on-state
                        _skip-history
                        _retry-predicate)
                 (setq
                  event on-event
                  snapshot on-snapshot
                  begin on-begin
                  state on-state)
                 stream))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id &rest _)
                 (error "Unexpected mutation"))))
      (with-temp-buffer
        (let ((omnigent-conversation--session-id "session"))
          (omnigent-conversation-mode))
        (funcall snapshot
                 200
                 '((items . [])
                   (pending_inputs . [])
                   (pending_elicitations . [])))
        (should-not buffer-read-only)
        (funcall state 'connected)
        (should-not buffer-read-only)
        (insert "composer draft")
        (omnigent-conversation--elicitation-put
         '((elicitation_id . "keep")))
        (let ((draft
               (omnigent-conversation-elicitation-draft "keep")))
          (puthash "answer" "elicitation draft" draft)
          (omnigent-conversation-elicitation-set-draft "keep" draft))
        (funcall state 'disconnected)
        (should-not buffer-read-only)
        (should-not (omnigent-conversation-ready-p))
        (should-error
         (omnigent-conversation-interrupt)
         :type 'user-error)
        (should-error
         (omnigent-conversation-set-model "model")
         :type 'user-error)
        (should-error
         (omnigent-conversation-elicitation-submit
          "keep" 'decline nil)
         :type 'user-error)
        (funcall begin)
        (funcall event
                 "session.input.consumed"
                 '((data
                    .
                    ((item_id . "a")
                     (type . "message")
                     (cleared_pending_id . "input-a")
                     (data . ((role . "user") (content . "A")))))))
        (funcall event
                 "response.elicitation_resolved"
                 '((elicitation_id . "resolved")))
        (funcall event
                 "session.status"
                 '((status . "running") (response_id . "new")))
        (funcall event
                 "response.completed"
                 '((response . ((id . "new")))))
        (funcall snapshot
                 200
                 '((active_response_id . "old")
                   (items
                    .
                    [((id . "a")
                      (type . "message")
                      (data . ((role . "user") (content . "A"))))])
                   (pending_inputs
                    . [((pending_id . "input-b") (content . "B"))])
                   (pending_elicitations
                    .
                    [((elicitation_id . "keep"))
                     ((elicitation_id . "resolved"))])))
        (should-not buffer-read-only)
        (should-not (omnigent-conversation-ready-p))
        (should (equal omnigent-conversation--order '("a")))
        (should
         (equal
          (mapcar
           (lambda (input)
             (alist-get 'pending_id input))
           omnigent-conversation--pending-inputs)
          '("input-b")))
        (should-not
         (gethash "resolved" omnigent-conversation--elicitations))
        (should
         (equal
          (gethash
           "answer" (omnigent-conversation-elicitation-draft "keep"))
          "elicitation draft"))
        (should-not omnigent-conversation--response-id)
        (funcall state 'connected)
        (should-not buffer-read-only)
        (should
         (equal
          (buffer-substring-no-properties
           omnigent-conversation--prompt-start (point-max))
          "composer draft"))))))

(ert-deftest omnigent-conversation-send-reconnects-on-demand ()
  "Send once after both traffic and snapshot arrive, preserving drafts on failure."
  (dolist (order
           '((snapshot connected)
             (connected snapshot)
             (disconnected)
             (403 connected snapshot)
             (499 snapshot connected)
             (403 connected 500)))
    (let (state
          snapshot
          begin
          retry
          sent
          (starts 0))
      (cl-letf (((symbol-function
                  'omnigent-transport-start-session-stream)
                 (lambda (_id
                          _event
                          snapshot-callback
                          _error
                          connect
                          state-callback
                          _skip-history
                          retry-predicate)
                   (cl-incf starts)
                   (setq
                    state state-callback
                    snapshot snapshot-callback
                    begin connect
                    retry retry-predicate)
                   (funcall state 'connecting)
                   (funcall begin)
                   (omnigent-transport--make-stream)))
                ((symbol-function 'omnigent--conversation-dispatch)
                 (lambda (text) (push text sent))))
        (with-temp-buffer
          (let ((omnigent-conversation--session-id "session")
                (omnigent--conversation-opening-side-chat t))
            (omnigent-conversation-mode))
          (when (integerp (car order))
            (funcall snapshot (pop order) nil)
            (should omnigent-conversation--invalid))
          (unless omnigent-conversation--invalid
            (funcall state 'disconnected))
          (should-not (funcall retry))
          (should (= starts 1))
          (insert "send this")
          (should (= starts 1))
          (omnigent-conversation-send)
          (should (= starts 2))
          (should-not buffer-read-only)
          (should (timerp omnigent--indicator-timer))
          (should
           (string-search
            "  Reconnecting session\n\n"
            (buffer-substring-no-properties
             omnigent-conversation--pending-start
             omnigent-conversation--composer-label)))
          (should-error
           (omnigent-conversation-send)
           :type 'user-error)
          (insert " and keep this edit")
          (dolist (step order)
            (should-not sent)
            (pcase step
              ('snapshot
               (funcall snapshot
                        200
                        '((items . [])
                          (pending_inputs . [])
                          (pending_elicitations . []))))
              ((pred integerp) (funcall snapshot step nil))
              (_ (funcall state step))))
          (should
           (equal
            sent
            (when (memq 'snapshot order)
              '("send this"))))
          (should-not omnigent-conversation--reconnecting-send)
          (should-not omnigent--indicator-timer)
          (should-not buffer-read-only)
          (should
           (string-suffix-p
            "send this and keep this edit" (buffer-string)))
          (when (integerp (car (last order)))
            (should omnigent-conversation--invalid)
            (insert " and retry")
            (omnigent-conversation-send)
            (should (= starts 3))
            (funcall state 'connected)
            (funcall snapshot
                     200
                     '((items . [])
                       (pending_inputs . [])
                       (pending_elicitations . [])))
            (should
             (equal
              sent '("send this and keep this edit and retry")))))))))

(ert-deftest
    omnigent-conversation-recovery-stops-synchronous-snapshot-failure
    ()
  "Stop the assigned stream even when snapshot setup fails before start returns."
  (let ((stream (omnigent-transport--make-stream)))
    (cl-letf (((symbol-function
                'omnigent-transport-start-session-stream)
               (lambda (_id _event snapshot &rest _)
                 (funcall snapshot nil "Request setup failed")
                 stream)))
      (with-temp-buffer
        (let ((omnigent-conversation--session-id "session"))
          (omnigent-conversation-mode))
        (should omnigent-conversation--invalid)
        (should-not buffer-read-only)
        (should (omnigent-stream-stopped stream))))))

(ert-deftest omnigent-conversation-retries-transient-snapshot-failure
    ()
  "Retry temporary failures in place while preserving the composer draft."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "retry"
     omnigent-conversation--status "running")
    (insert "draft")
    (let (retry
          connected)
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_delay _repeat callback &rest _)
                   (setq retry callback)))
                ((symbol-function 'omnigent--conversation-connect)
                 (lambda () (setq connected t))))
        (omnigent-conversation--invalidate 503 nil)
        (should retry)
        (should-not buffer-read-only)
        (funcall retry)
        (should connected)
        (should-not omnigent-conversation--invalid)
        (should omnigent-conversation--loading)
        (should-not buffer-read-only)
        (should (equal (buffer-string) "draft"))))))

(ert-deftest omnigent-conversation-retry-rule ()
  "Retry only when the server is reachable and the turn is active or shown."
  (let ((omnigent-sessions-updates nil)
        (visibility t))
    (save-window-excursion
      (with-temp-buffer
        (cl-letf (((symbol-function 'frame-visible-p)
                   (lambda (&optional _) visibility)))
          (should-not (omnigent-conversation--retry-p))
          (setq omnigent-conversation--status "running")
          (should (omnigent-conversation--retry-p))
          (setq omnigent-conversation--status "idle")
          (should-not (omnigent-conversation--retry-p))
          (set-window-buffer (selected-window) (current-buffer))
          (should (omnigent-conversation--retry-p))
          (setq visibility 'icon)
          (should-not (omnigent-conversation--retry-p))
          (setq
           visibility t
           omnigent-sessions-updates (omnigent-transport--make-session-updates))
          (should-not (omnigent-conversation--retry-p))
          (setf (omnigent-session-updates-connected
                 omnigent-sessions-updates)
                t)
          (should (omnigent-conversation--retry-p)))))))

(ert-deftest omnigent-conversation-defers-snapshot-retry ()
  "Hold a temporary snapshot failure until the retry rule allows it."
  (let ((omnigent-sessions-updates
         (omnigent-transport--make-session-updates))
        (omnigent-sessions--buffers nil)
        connected)
    (with-temp-buffer
      (setq
       omnigent-conversation-session-id "retry"
       omnigent-conversation--status "running"
       omnigent-conversation--stream (omnigent-transport--make-stream)
       omnigent-sessions--buffers (list (cons "retry" (current-buffer))))
      (cl-letf (((symbol-function 'run-at-time)
                 (lambda (_delay _repeat callback &rest _) callback))
                ((symbol-function 'omnigent--conversation-connect)
                 (lambda () (setq connected t))))
        (ert-info
         ("Wait while the server is unreachable")
         (omnigent-conversation--invalidate 503 nil)
         (should omnigent-conversation--invalid)
         (should-not omnigent-conversation--retry-timer)
         (omnigent--recover-conversations)
         (should-not connected))
        (ert-info
         ("Retry when the WebSocket opens")
         (setf (omnigent-session-updates-connected
                omnigent-sessions-updates)
               t)
         (omnigent--recover-conversations)
         (should connected)
         (should-not omnigent-conversation--invalid))
        (ert-info
         ("Check the rule again when the timer fires")
         (setq connected nil)
         (omnigent-conversation--invalidate 503 nil)
         (should omnigent-conversation--retry-timer)
         (setf (omnigent-session-updates-connected
                omnigent-sessions-updates)
               nil)
         (funcall omnigent-conversation--retry-timer)
         (should-not connected)
         (should-not omnigent-conversation--retry-timer)
         (setf (omnigent-session-updates-connected
                omnigent-sessions-updates)
               t)
         (omnigent--recover-conversations)
         (should connected))
        (ert-info
         ("Never retry a failure that is not temporary")
         (setq connected nil)
         (omnigent-conversation--invalidate
          nil "Invalid session snapshot")
         (should-not omnigent-conversation--retry-timer)
         (omnigent--recover-conversations)
         (should-not connected))))))

(ert-deftest
    omnigent-conversation-recovery-failure-freezes-and-rejects-late-work
    ()
  "Stop the failed stream and retain editable drafts and history."
  (with-temp-buffer
    (setq
     omnigent-conversation--items (make-hash-table :test 'equal)
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--loading t
     omnigent-conversation--stream (omnigent-transport--make-stream))
    (insert "draft")
    (omnigent-conversation--put-item
     '((id . "old") (content . "keep")))
    (omnigent-conversation--event
     "response.output_item.done" '((item . ((id . "new")))))
    (omnigent-conversation--snapshot 503 '((detail . "Unavailable")))
    (should-not buffer-read-only)
    (should omnigent-conversation--invalid)
    (should (omnigent-stream-stopped omnigent-conversation--stream))
    (should-not omnigent-conversation--pending-events)
    (omnigent-conversation--event
     "response.output_item.done" '((item . ((id . "late")))))
    (omnigent-conversation--snapshot
     200
     '((items . [])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (omnigent-conversation--connection-state 'connected)
    (let (called)
      (omnigent-conversation--sent (current-buffer) nil 202 nil)
      (omnigent-conversation--elicitation-submitted
       (current-buffer)
       "old"
       (lambda (&rest _) (setq called t))
       202
       nil)
      (should-not called))
    (should-not buffer-read-only)
    (should (equal omnigent-conversation--order '("old")))
    (should (equal (buffer-string) "draft"))))

(ert-deftest
    omnigent-conversation-recovery-validates-before-replacement
    ()
  "Missing required snapshot arrays invalidate without deleting existing state."
  (dolist (body
           '(nil
             ((items . []))
             ((items . [((content . "no id"))])
              (pending_inputs . [])
              (pending_elicitations . []))
             ((items . [])
              (pending_inputs . [])
              (pending_elicitations . [((params . nil))]))))
    (with-temp-buffer
      (setq omnigent-conversation--items
            (make-hash-table :test 'equal))
      (omnigent-conversation--put-item '((id . "old")))
      (omnigent-conversation--snapshot 200 body)
      (should-not buffer-read-only)
      (should (equal omnigent-conversation--order '("old"))))))

(ert-deftest omnigent-conversation-recovery-bounds-event-buffer ()
  "Overflow invalidates rather than silently dropping events and claiming success."
  (with-temp-buffer
    (let ((omnigent-conversation-recovery-event-limit 1))
      (setq omnigent-conversation--loading t)
      (omnigent-conversation--event "session.heartbeat" nil)
      (omnigent-conversation--event "session.heartbeat" nil)
      (should omnigent-conversation--invalid)
      (should-not buffer-read-only)
      (should-not omnigent-conversation--pending-events))))

(ert-deftest
    omnigent-conversation-recovery-overlap-keeps-committed-content
    ()
  "Buffered added and delta events cannot regress a committed snapshot item."
  (with-temp-buffer
    (setq
     omnigent-conversation--items (make-hash-table :test 'equal)
     omnigent-conversation--elicitations (make-hash-table :test 'equal)
     omnigent-conversation--elicitation-drafts (make-hash-table :test 'equal)
     omnigent-conversation--loading t)
    (omnigent-conversation--event
     "response.output_item.added"
     '((item . ((id . "a") (type . "message") (content . "")))))
    (omnigent-conversation--event
     "response.output_text.delta" '((item_id . "a") (delta . "full")))
    (omnigent-conversation--snapshot
     200
     '((items . [((id . "a") (type . "message") (content . "full"))])
       (pending_inputs . [])
       (pending_elicitations . [])))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "a" omnigent-conversation--items))
      "full"))
    (omnigent-conversation--event
     "response.output_text.delta" '((item_id . "a") (delta . "late")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "a" omnigent-conversation--items))
      "full"))
    (omnigent-conversation--event
     "response.output_item.done"
     '((item . ((id . "a") (content . "final")))))
    (should (equal omnigent-conversation--order '("a")))
    (should
     (equal
      (omnigent-conversation--text
       (gethash "a" omnigent-conversation--items))
      "final"))))

(ert-deftest omnigent-create-prefetches-skill-completions ()
  "Use host skills until the first successful session catalog arrives."
  (dolist (order '(early late stale))
    (with-temp-buffer
      (let ((draft
             (list
              omnigent-transport--generation
              '(host_type . "external")
              '(host_id . "host")
              '(workspace . "/my repo")))
            (buffer (current-buffer))
            (host '((skills . [((name . "review"))]) (warnings . [])))
            fetch
            create)
        (cl-letf
            (((symbol-function 'omnigent-transport-request)
              (lambda (_method path callback)
                (should
                 (equal
                  path
                  "/v1/skills?host_id=host&harness=codex&path=%2Fmy%20repo&agent_id=a"))
                (setq fetch callback)))
             ((symbol-function 'omnigent-sessions--submit-create)
              (lambda (_generation fields callback)
                (should fetch)
                (should-not (assq 'skill_harness fields))
                (setq create callback)))
             ((symbol-function 'omnigent-sessions--created) #'ignore)
             ((symbol-function 'omnigent-sessions-buffer)
              (lambda (_id) buffer)))
          (omnigent--create-apply-agent
           draft '((id . "a") (harness . "codex")))
          (omnigent--create-send draft nil)
          (when (eq order 'early)
            (funcall fetch 200 host))
          (funcall create 201 '((id . "session")))
          (when (eq order 'stale)
            (omnigent--conversation-command-catalog-result
             buffer 200 '((skills . []) (warnings . []))))
          (unless (eq order 'early)
            (funcall fetch 200 host))
          (should
           (equal
            omnigent--conversation-command-skills
            (unless (eq order 'stale)
              '(("/review"))))))))))

(ert-deftest omnigent-conversation-refreshes-skill-completions ()
  "Retry discovery without losing completions or overlapping requests."
  (with-temp-buffer
    (let ((omnigent-conversation-session-id "session")
          (omnigent--conversation-command-skills '(("/cached")))
          callbacks)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path callback)
                   (push callback callbacks))))
        (omnigent--conversation-refresh-skills (current-buffer))
        (omnigent--conversation-refresh-skills (current-buffer))
        (should (= 1 (length callbacks)))
        (funcall (pop callbacks) 503 nil)
        (should
         (assoc "/cached" omnigent--conversation-command-skills))
        (omnigent--conversation-refresh-skills (current-buffer))
        (funcall (pop callbacks) 200 '((skills . []) (warnings . [])))
        (should-not omnigent--conversation-command-skills)))))

(ert-deftest omnigent-conversation-slash-skill-submission ()
  "Discover and submit a skill with the existing pending message flow."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--prompt-start (copy-marker (point-min))
     omnigent-conversation--items (make-hash-table :test 'equal))
    (insert "/review this")
    (let (catalog
          event
          callback)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id _method path cb &rest _)
                   (setq catalog cb)
                   (should
                    (equal path "/v1/skills?session_id=session"))))
                ((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id payload cb)
                   (setq
                    event payload
                    callback cb))))
        (omnigent-conversation-send)
        (funcall catalog
                 200
                 '((skills . [((name . "review"))]) (warnings . [])))
        (should
         (equal
          (alist-get "type" event nil nil #'equal) "slash_command"))
        (should
         (equal
          (alist-get "arguments"
                     (alist-get "data" event nil nil #'equal)
                     nil nil #'equal)
          "this"))
        (funcall callback
                 202
                 '((queued . t) (item_id . "skill-item")))
        (should (equal (buffer-string) ""))
        (should
         (equal
          (omnigent-conversation--text
           (gethash "skill-item" omnigent-conversation--items))
          "/review this"))))))

(ert-deftest omnigent-conversation-slash-commands-use-local-actions ()
  "Use local setting and control actions without sending user messages."
  (with-temp-buffer
    (setq
     omnigent-conversation-session-id "session"
     omnigent-conversation--prompt-start (copy-marker (point-min)))
    (let (value
          event
          callback)
      (cl-letf (((symbol-function 'omnigent-conversation-set-model)
                 (lambda (&optional model) (setq value model)))
                ((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id data cb)
                   (setq
                    event data
                    callback cb))))
        (insert "/model sample")
        (omnigent-conversation-send)
        (should (equal value "sample"))
        (should (equal (buffer-string) ""))
        (insert "/compact extra")
        (should-error (omnigent-conversation-send) :type 'user-error)
        (erase-buffer)
        (insert "/compact")
        (omnigent-conversation-send)
        (should (equal event '(("type" . "compact"))))
        (funcall callback 200 nil)
        (should (equal (buffer-string) ""))))))

(ert-deftest
    omnigent-file-completion-fetches-directories-and-paginates
    ()
  "Complete files from the requested directory and follow listing pages."
  (with-temp-buffer
    (let ((omnigent-conversation--prompt-start
           (copy-marker (point-min)))
          (omnigent-conversation-session-id "test")
          (omnigent--file-search-support
           (list
            omnigent-transport--generation
            (cons (list "test") 'unsupported)))
          (omnigent--file-completion-cache
           (make-hash-table :test 'equal))
          (omnigent-completion-frontend nil)
          requests)
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method path callback &optional _data)
                   (push (cons path callback) requests))))
        (insert "look @src/ma")
        (should-not
         (all-completions "@src/ma" #'omnigent--file-candidates))
        (should (string-match-p "filesystem/src?" (caar requests)))
        (funcall (cdar requests)
                 200
                 '((data . [((name . "main.el") (type . "file"))])
                   (has_more . t)
                   (last_id . "src/main.el")))
        (should (= (length requests) 2))
        (funcall (cdar requests)
                 200
                 '((data . [((name . "map.el") (type . "file"))])))
        (should
         (equal
          (all-completions
           "@src/ma" #'omnigent--file-candidates)
          '("@src/main.el" "@src/map.el")))))))

(ert-deftest omnigent-upload-file-to-original-composer ()
  "Keep the draft and attach the upload only to the requesting session."
  (let (callback)
    (with-temp-buffer
      (setq-local omnigent-conversation-session-id "session-a")
      (setq-local omnigent-conversation--prompt-start
                  (copy-marker (point-min)))
      (insert "Review")
      (omnigent--attachment-set '("src/a.el"))
      (cl-letf (((symbol-function 'omnigent-transport-upload-file)
                 (lambda (id name mime bytes done)
                   (should (equal id "session-a"))
                   (should (equal name "omnigent.el"))
                   (should (stringp mime))
                   (should (string-prefix-p ";;; omnigent.el" bytes))
                   (setq callback done))))
        (omnigent-conversation-upload-file
         (locate-library "omnigent.el")))
      (insert " both")
      (with-temp-buffer
        (funcall callback 201 '((id . "file_a"))))
      (should
       (equal
        (buffer-substring-no-properties
         (point-min) (car (omnigent--attachment-bounds)))
        "Review both"))
      (should
       (equal
        (omnigent--attachment-paths)
        '("src/a.el" ((type . "input_file")
           (file_id . "file_a")
           (filename . "omnigent.el"))))))))

(ert-deftest omnigent-file-attachments-send-and-delete ()
  "Attach multiple files, delete one, and send the remaining path."
  (with-temp-buffer
    (let ((omnigent-conversation--prompt-start
           (copy-marker (point-min)))
          (omnigent-conversation-header-data
           '((harness . "codex-native")))
          (omnigent-conversation--sending nil)
          sent
          draft)
      (insert "Review @src/a.el")
      (omnigent--file-completion-exit "@src/a.el" 'finished)
      (insert " and @src/b.el")
      (omnigent--file-completion-exit "@src/b.el" 'finished)
      (should
       (equal (omnigent--attachment-paths) '("src/a.el" "src/b.el")))
      (goto-char (point-max))
      (search-backward "src/a.el")
      (forward-char (length "src/a.el"))
      (omnigent-conversation-delete-backward 1)
      (should (equal (omnigent--attachment-paths) '("src/b.el")))
      (cl-letf (((symbol-function 'omnigent--conversation-message)
                 (lambda (text)
                   (setq
                    sent text
                    draft omnigent--conversation-submitted-draft))))
        (omnigent-conversation-send))
      (should (string-prefix-p "[Attached file: src/b.el]\n\n" sent))
      (should (equal draft (buffer-string))))))

(defmacro omnigent-conversation-test--with-image-reads
    (reads &rest body)
  "Run BODY with stubbed image reads recorded in READS.
Workspace reads return PNG bytes; family reads return GIF bytes.
Images are lists of the bytes and the maximum width."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'omnigent-workspace-read-file)
              (lambda (id path callback)
                (push (list 'workspace id path) ,reads)
                (funcall callback 200 "png")))
             ((symbol-function 'omnigent-workspace-read-family-file)
              (lambda (id path callback)
                (push (list 'family id path) ,reads)
                (funcall callback 200 "gif")))
             ((symbol-function 'omnigent-conversation--image-create)
              (lambda (bytes pixels) (list 'image bytes pixels)))
             ((symbol-function 'frame-char-width)
              (lambda (&rest _) 10)))
     ,@body))

(ert-deftest omnigent-conversation-renders-workspace-images ()
  "Show workspace and family images inline, fitted to the given width."
  (with-temp-buffer
    (let ((omnigent-conversation-session-id "session")
          (omnigent-conversation--workspace-context
           '((workspace . "/workspace")))
          reads)
      (insert "![a](shots/a.png) and ![b](/child/b.png)")
      (omnigent-conversation-test--with-image-reads reads
        (should
         (omnigent-conversation--markdown-images
          (point-min) (point-max) 60)))
      (should
       (equal
        (reverse reads)
        '((workspace "session" "shots/a.png")
          (family "session" "/child/b.png"))))
      (goto-char (point-min))
      (should
       (equal
        (get-text-property (point) 'display) '(image "png" 600)))
      (search-forward "![b]")
      (should
       (equal
        (get-text-property (point) 'display) '(image "gif" 600)))
      (should
       (eq
        (get-text-property (point) 'keymap)
        omnigent-conversation-markdown-link-map)))))

(ert-deftest omnigent-conversation-delayed-workspace-image ()
  "Render a downloaded image when redisplay starts before the link."
  (with-temp-buffer
    (insert "Here is the chart:\n\n")
    (let ((link (point))
          (omnigent-conversation-session-id "session")
          (omnigent-conversation--workspace-context
           '((workspace . "/workspace")))
          callback)
      (insert "![Build chart](chart.png)")
      (put-text-property
       (point-min)
       (point-max)
       'omnigent-conversation-markdown
       "reply")
      (let ((omnigent-conversation--prompt-start (point-max)))
        (cl-letf (((symbol-function 'omnigent-workspace-read-file)
                   (lambda (_id _path done) (setq callback done)))
                  ((symbol-function
                    'omnigent-conversation--image-create)
                   (lambda (bytes _pixels) (list 'image bytes))))
          (omnigent-conversation--markdown-fontify
           (point-min) (point-max))
          ;; A redraw can replace the link before the download finishes.
          (omnigent-conversation--markdown-apply
           (point-min) (point-max) t)
          (funcall callback 200 "png")
          (omnigent-conversation--markdown-fontify
           (point-min) (point-max))
          (should
           (equal
            (get-text-property link 'display) '(image "png"))))))))

(ert-deftest omnigent-conversation-table-width-keeps-point ()
  "Measure windows that show the buffer without moving point to them."
  (save-window-excursion
    (let ((buffer (generate-new-buffer " *table-width*")))
      (unwind-protect
          (let ((window (split-window)))
            (set-window-buffer window buffer)
            (with-current-buffer buffer
              (insert (make-string 300 ?x))
              (set-window-point window 10)
              (goto-char 250)
              (should (> (omnigent-conversation--table-width) 0))
              (should (= (point) 250))))
        (kill-buffer buffer)))))

(ert-deftest omnigent-conversation-refits-images-without-download ()
  "Re-render a cached image at a new width without downloading it again."
  (with-temp-buffer
    (let ((omnigent-conversation-session-id "session")
          (omnigent-conversation--workspace-context
           '((workspace . "/workspace")))
          reads)
      (insert "![a](a.png)")
      (omnigent-conversation-test--with-image-reads reads
        (omnigent-conversation--markdown-images
         (point-min) (point-max) 60)
        (omnigent-conversation--markdown-images
         (point-min) (point-max) 30))
      (should (= (length reads) 1))
      (should
       (equal
        (get-text-property (point-min) 'display)
        '(image "png" 300))))))

(ert-deftest omnigent-conversation-keeps-image-link-on-failure ()
  "Leave the link and skip later downloads when an image read fails."
  (with-temp-buffer
    (let ((omnigent-conversation-session-id "session")
          (omnigent-conversation--workspace-context
           '((workspace . "/workspace")))
          (reads 0))
      (insert
       "![a](a.png) ![b](https://example.com/b.png) ![c](c.txt)")
      (cl-letf (((symbol-function 'omnigent-workspace-read-file)
                 (lambda (_id _path callback)
                   (setq reads (1+ reads))
                   (funcall callback 404 "missing"))))
        (omnigent-conversation--markdown-images
         (point-min) (point-max) 60)
        (omnigent-conversation--markdown-images
         (point-min) (point-max) 60))
      (should (= reads 1))
      (should
       (eq (gethash "a.png" omnigent-conversation--images) 'failed))
      (should-not
       (text-property-not-all
        (point-min) (point-max) 'display nil)))))

(ert-deftest omnigent-conversation-follows-workspace-file-links ()
  "Use the session API for rendered relative and absolute workspace links."
  (dolist (target '("src/a.el:3" "/workspace/src/a.el:3"))
    (with-temp-buffer
      (let ((omnigent-conversation-session-id "session")
            (omnigent-conversation--workspace-context
             '((workspace . "/workspace")))
            opened)
        (insert (format "[Source](%s)" target))
        (omnigent-conversation--markdown-apply
         (point-min) (point-max) t)
        (goto-char (+ (point-min) 2))
        (cl-letf (((symbol-function 'omnigent--workspace-open-file)
                   (lambda (&rest args) (setq opened args))))
          (call-interactively (key-binding (kbd "RET"))))
        (should (equal opened '("session" "src/a.el" 3)))))))

(ert-deftest omnigent-conversation-opens-links-outside-workspace ()
  "Pass absolute links outside the workspace on for a family read."
  (with-temp-buffer
    (let ((omnigent-conversation-session-id "session")
          (omnigent-conversation--workspace-context
           '((workspace . "/workspace")))
          opened)
      (insert "[Shot](/workspace-worktrees/child/shot.png)")
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) t)
      (goto-char (+ (point-min) 2))
      (cl-letf (((symbol-function 'omnigent--workspace-open-file)
                 (lambda (&rest args) (setq opened args))))
        (call-interactively (key-binding (kbd "RET"))))
      (should
       (equal
        opened
        '("session" "/workspace-worktrees/child/shot.png" nil))))))

(ert-deftest omnigent-workspace-opens-family-file-copy ()
  "Read absolute paths through the family scope and keep the source."
  (with-temp-buffer
    (let (opened
          requested)
      (unwind-protect
          (cl-letf (((symbol-function
                      'omnigent-workspace-read-family-file)
                     (lambda (id path callback)
                       (setq requested (list id path))
                       (funcall callback 200 "png")))
                    ((symbol-function 'omnigent-workspace-read-file)
                     (lambda (&rest _) (error "Unexpected read")))
                    ((symbol-function 'pop-to-buffer)
                     (lambda (buffer &rest _) (setq opened buffer))))
            (omnigent--workspace-open-file
             "session" "/child/shot.txt")
            (should (equal requested '("session" "/child/shot.txt")))
            (with-current-buffer opened
              (should-not buffer-read-only)
              (should
               (equal
                omnigent--workspace-file-source
                (list
                 omnigent-transport--generation
                 "session"
                 "/child/shot.txt")))))
        (when (buffer-live-p opened)
          (kill-buffer opened))))))

(ert-deftest omnigent-workspace-opens-editable-local-copy ()
  "Open the downloaded bytes at the requested line and clean up the copy."
  (with-temp-buffer
    (let (opened
          file
          directory)
      (unwind-protect
          (cl-letf (((symbol-function 'omnigent-workspace-read-file)
                     (lambda (_id _path callback)
                       (funcall callback 200 "one\n two\n")))
                    ((symbol-function 'pop-to-buffer)
                     (lambda (buffer &rest _) (setq opened buffer))))
            (omnigent--workspace-open-file "session" "src/file.txt" 2)
            (with-current-buffer opened
              (setq
               file buffer-file-name
               directory (file-name-directory file))
              (should-not buffer-read-only)
              (should
               (equal (file-name-nondirectory file) "file.txt"))
              (should (equal (buffer-string) "one\n two\n"))
              (should (= (line-number-at-pos) 2))
              (should
               (equal
                omnigent--workspace-file-source
                (list
                 omnigent-transport--generation
                 "session"
                 "src/file.txt")))))
        (when (buffer-live-p opened)
          (kill-buffer opened)))
      (should-not (file-exists-p file))
      (should-not (file-directory-p directory)))))

(ert-deftest omnigent-attachment-button-opens-session-file ()
  "Keep attachment buttons active after Markdown fontification."
  (with-temp-buffer
    (let ((omnigent-conversation--prompt-start
           (copy-marker (point-min)))
          (omnigent-conversation-session-id "session")
          (omnigent-conversation-host-id "host")
          opened)
      (insert "Review")
      (omnigent--attachment-set '("src/a.el:4-8"))
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) nil)
      (goto-char (point-min))
      (search-forward "Attached (files)")
      (should
       (eq
        (get-text-property (1- (point)) 'face)
        'omnigent-conversation-attachment))
      (search-forward "src/a.el:4-8")
      (let ((button (button-at (1- (point)))))
        (should button)
        (should (eq (get-text-property (1- (point)) 'face) 'link))
        (should
         (eq (get-text-property (1- (point)) 'font-lock-face) 'link))
        (cl-letf (((symbol-function 'omnigent--workspace-open-file)
                   (lambda (&rest args) (setq opened args))))
          (button-activate button))
        (should (equal opened '("session" "src/a.el" 4)))))))

(ert-deftest omnigent-attach-file-to-session-family-preview ()
  "Attach selected lines with the original absolute server path."
  (save-window-excursion
    (with-temp-buffer
      (let ((target (current-buffer)))
        (setq-local omnigent-conversation--prompt-start
                    (copy-marker (point-min)))
        (switch-to-buffer target)
        (cl-letf (((symbol-function 'omnigent-sessions-row)
                   (lambda (id)
                     (should (equal id "session"))
                     '((id . "session"))))
                  ((symbol-function 'omnigent--conversation-buffer)
                   (lambda (&rest _) target))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (car (all-completions "" table))))
                  ((symbol-function 'use-region-p) (lambda () t)))
          (with-temp-buffer
            (setq
             buffer-file-name "/tmp/omnigent-workspace-x/a.txt"
             omnigent--workspace-file-source
             (list
              omnigent-transport--generation
              "session"
              "/child/a.txt"))
            (insert "one\n")
            (set-mark (point))
            (insert "two\n")
            (omnigent-attach-file-to-session))
          (should
           (equal
            (omnigent--attachment-paths) '("/child/a.txt:2-2"))))))))

(ert-deftest omnigent-attach-file-to-session-requires-visited-file ()
  "Report a user error before resolving a path in a non-file buffer."
  (with-temp-buffer
    (let ((err
           (should-error
            (omnigent-attach-file-to-session)
            :type 'user-error)))
      (should
       (equal (cadr err) "This buffer does not visit a file")))))

(ert-deftest omnigent-attach-file-to-session-selects-region-and-window
    ()
  "Attach the selected lines to the newest matching session's composer."
  (save-window-excursion
    (let* ((source (generate-new-buffer " *omnigent-file-test*"))
           (target (generate-new-buffer " *omnigent-target-test*"))
           (rows
            '(((id . "old")
               (title . "Old")
               (host_id . "host")
               (workspace . "/repo")
               (updated_at . 1))
              ((id . "new")
               (title . "New")
               (host_id . "host")
               (workspace . "/repo")
               (updated_at . 2))
              ((id . "other")
               (host_id . "host")
               (workspace . "/repo-other")
               (updated_at . 3))))
           choices)
      (unwind-protect
          (progn
            (with-current-buffer target
              (setq-local omnigent-conversation--prompt-start
                          (copy-marker (point-min)))
              (insert "draft"))
            (switch-to-buffer source)
            (setq buffer-file-name "/repo/src/a.el")
            (insert "first\nsecond\nthird\n")
            (goto-char (point-min))
            (forward-line 1)
            (push-mark
             (save-excursion
               (forward-line 1)
               (point))
             t t)
            (setq
             mark-active t
             transient-mark-mode t)
            (cl-letf (((symbol-function 'omnigent-sessions-visible)
                       (lambda () rows))
                      ((symbol-function 'current-time)
                       (lambda () (seconds-to-time 121)))
                      ((symbol-function
                        'omnigent-workspace-host-mapping)
                       (lambda (_) 'local))
                      ((symbol-function 'completing-read)
                       (lambda (_prompt collection &rest _)
                         (let* ((metadata
                                 (completion-metadata
                                  "" collection nil))
                                (sorter
                                 (completion-metadata-get
                                  metadata 'display-sort-function)))
                           (setq choices
                                 (funcall sorter
                                          (all-completions
                                           "" collection)))
                           (car choices))))
                      ((symbol-function
                        'omnigent--conversation-buffer)
                       (lambda (id _title &optional _)
                         (should (equal id "new"))
                         target)))
              (omnigent-attach-file-to-session))
            (should (equal (car choices) "New (1m ago) [new]"))
            (should (equal (cadr choices) "Old (2m ago) [old]"))
            (should (eq (window-buffer (selected-window)) target))
            (should
             (equal (omnigent--attachment-paths) '("src/a.el:2-2")))
            (should (string-prefix-p "draft" (buffer-string))))
        (kill-buffer source)
        (kill-buffer target)))))

(ert-deftest omnigent-attach-file-to-session-resolves-symlinks ()
  "Attach a nested file when the file and workspace paths use symlinks."
  (let* ((directory (make-temp-file "omnigent-attach-" t))
         (root (expand-file-name "project" directory))
         (workspace (expand-file-name "workspace" directory))
         (file (expand-file-name "src/a.el" root))
         (alias (expand-file-name "alias.el" directory)))
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (let ((target (current-buffer)))
              (make-directory (file-name-directory file) t)
              (write-region "" nil file nil 'silent)
              (make-symbolic-link root workspace)
              (make-symbolic-link file alias)
              (setq-local omnigent-conversation--prompt-start
                          (copy-marker (point-min)))
              (switch-to-buffer target)
              (cl-letf (((symbol-function 'omnigent-sessions-visible)
                         (lambda ()
                           `(((id . "session")
                              (host_id . "host")
                              (workspace . ,workspace)))))
                        ((symbol-function
                          'omnigent-workspace-host-mapping)
                         (lambda (_) 'local))
                        ((symbol-function 'completing-read)
                         (lambda (_prompt table &rest _)
                           (car (all-completions "" table))))
                        ((symbol-function
                          'omnigent--conversation-buffer)
                         (lambda (&rest _) target)))
                (dolist (name (list file alias))
                  (with-temp-buffer
                    (setq buffer-file-name name)
                    (omnigent-attach-file-to-session))
                  (should
                   (equal (omnigent--attachment-paths) '("src/a.el")))
                  (omnigent--attachment-set nil))))))
      (delete-directory directory t))))

(ert-deftest
    omnigent-attach-remote-file-matches-without-filesystem-access
    ()
  "Match remote files by prefix and path without resolving symlinks."
  (save-window-excursion
    (with-temp-buffer
      (let ((target (current-buffer))
            (omnigent-host-address-function
             (lambda (_) "dev@runner")))
        (setq-local omnigent-conversation--prompt-start
                    (copy-marker (point-min)))
        (switch-to-buffer target)
        (cl-letf (((symbol-function 'omnigent-sessions-visible)
                   (lambda ()
                     '(((id . "session")
                        (host_id . "runner")
                        (workspace . "/repo")))))
                  ((symbol-function 'omnigent--conversation-buffer)
                   (lambda (&rest _) target))
                  ((symbol-function 'completing-read)
                   (lambda (_prompt table &rest _)
                     (car (all-completions "" table))))
                  ((symbol-function 'file-truename)
                   (lambda (&rest _)
                     (ert-fail "Unexpected filesystem lookup"))))
          (with-temp-buffer
            (setq buffer-file-name "/ssh:dev@runner:/repo/src/a.el")
            (omnigent-attach-file-to-session)
            (setq buffer-file-name "/ssh:dev@runner:/elsewhere/a.el")
            (should-error
             (omnigent-attach-file-to-session)
             :type 'user-error))
          (should
           (equal (omnigent--attachment-paths) '("src/a.el"))))))))

(provide 'omnigent-conversation-test)
;;; omnigent-conversation-test.el ends here
(ert-deftest
    omnigent-conversation-command-completion-at-composer-start
    ()
  "Complete and describe commands only at the composer start."
  (with-temp-buffer
    (insert "transcript\n/re")
    (let ((omnigent-conversation--prompt-start (copy-marker 12)))
      (omnigent--conversation-command-catalog-result
       (current-buffer) 200
       '((skills
          .
          [((name . "review") (description . "Review\nchanges."))
           ((name . "model") (description . "Skill description."))
           ((name . "report"))])
         (warnings . [])))
      (let* ((capf (omnigent--conversation-command-capf))
             (candidates (nth 2 capf))
             (annotate
              (plist-get (nthcdr 3 capf) :annotation-function)))
        (should (member "/review" candidates))
        (should (= 1 (cl-count "/model" candidates :test #'equal)))
        (should
         (equal (funcall annotate "/review") "  Review changes."))
        (should
         (equal
          (funcall annotate "/model")
          "  [name] Select or set the session model."))
        (should (member "/report" candidates))
        (should-not (funcall annotate "/report")))
      (insert " ")
      (should-not (omnigent--conversation-command-capf)))))

(ert-deftest omnigent-conversation-set-permission-uses-harness-modes
    ()
  "Prompt with the agent's modes and send the matching session field."
  (dolist (entry
           '(("claude-native" "plan" "permission_mode")
             ("codex-native" "ask-for-approval" "approval_mode")
             ("devin-native" "accept-edits" "permission_mode")))
    (pcase-let ((`(,harness ,mode ,field) entry))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-session-id "session"
         omnigent-conversation-header-data `((harness . ,harness)))
        (let (request)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt
                              choices _predicate require-match)
                       (should require-match)
                       (should (member mode choices))
                       (should-not
                        (member "bypassPermissions" choices))
                       mode))
                    ((symbol-function 'omnigent-transport--request)
                     (lambda (id method path callback data)
                       (setq request (list id method path data))
                       (funcall callback 200 nil))))
            (call-interactively
             #'omnigent-conversation-set-permission)
            (should
             (equal
              request
              `("session"
                "PATCH"
                "/v1/sessions/session"
                ((,field . ,mode)))))))))))

(ert-deftest
    omnigent-conversation-set-permission-rejects-unsupported-modes
    ()
  "Report unsupported agents and invalid modes before sending a request."
  (with-temp-buffer
    (setq major-mode 'omnigent-conversation-mode)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (&rest _)
                 (ert-fail "Unexpected permission change")))
              ((symbol-function 'completing-read)
               (lambda (&rest _)
                 (ert-fail "Unexpected permission prompt"))))
      (setq omnigent-conversation-header-data
            '((harness . "claude-sdk")))
      (should-error
       (omnigent-conversation-set-permission)
       :type 'user-error)
      (setq omnigent-conversation-header-data
            '((harness . "claude-native")))
      (should-error
       (omnigent-conversation-set-permission "bypassPermissions")
       :type 'user-error)
      (setq omnigent-conversation--permission-read-only t)
      (should-error
       (omnigent-conversation-set-permission "plan")
       :type 'user-error))))

(ert-deftest
    omnigent-conversation-keeps-response-heading-across-blocks
    ()
  "Repeat the assistant heading after user input within the same response."
  (with-temp-buffer
    (cl-letf (((symbol-function
                'omnigent-transport-start-session-stream)
               #'ignore))
      (let ((omnigent-conversation--session-id "session"))
        (omnigent-conversation-mode)))
    (setq omnigent-conversation-agent-name "Codex")
    (dolist (item
             '(((id . "first")
                (type . "message")
                (role . "assistant")
                (response_id . "r1")
                (content . "First"))
               ((id . "tool")
                (type . "reasoning")
                (content . "Think"))
               ((id . "second")
                (type . "message")
                (role . "assistant")
                (response_id . "r1")
                (content . "Second"))
               ((id . "user")
                (type . "message")
                (role . "user")
                (response_id . "r1")
                (content . "Steer"))
               ((id . "next")
                (type . "message")
                (role . "assistant")
                (response_id . "r1")
                (content . "Next"))
               ((id . "legacy")
                (type . "message")
                (role . "assistant")
                (content . "Legacy"))))
      (omnigent-conversation--put-item item)
      (omnigent-conversation--transcript-render))
    (goto-char (point-min))
    (should (= 3 (how-many "^Codex:")))
    (should (search-forward "Codex:\nFirst" nil t))
    (should (search-forward "Thinking" nil t))
    (should (search-forward "Second" nil t))
    (should (search-forward "You:\nSteer" nil t))
    (should (search-forward "Codex:\nNext" nil t))
    (should (search-forward "Codex:\nLegacy" nil t))
    (let ((second (gethash "second" omnigent-conversation--items)))
      (setf (alist-get 'content second) "Updated"))
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (should (search-forward "Thinking" nil t))
    (should (search-forward "Updated" nil t))
    (setq omnigent-conversation--order
          (delete "second" omnigent-conversation--order))
    (remhash "second" omnigent-conversation--items)
    (omnigent-conversation--transcript-render)
    (goto-char (point-min))
    (should-not (search-forward "Updated" nil t))
    (should (= 3 (how-many "^Codex:")))))

(ert-deftest
    omnigent-conversation-completes-and-sends-session-mentions
    ()
  "Complete cached sessions next to files and send their inline markers."
  (with-temp-buffer
    (let ((omnigent-conversation--prompt-start (point-min))
          (omnigent-conversation-session-id "current")
          (omnigent-conversation--connected t)
          (omnigent-sessions--children (make-hash-table :test 'equal))
          (omnigent-sessions--project-lists
           (make-hash-table :test 'equal))
          (omnigent-sessions
           '(((id . "current") (title . "Current"))
             ((id . "peer") (title . "Fix \"CI\""))))
          (omnigent--file-search-support
           (list
            omnigent-transport--generation
            (cons (list "current") 'unsupported)))
          (omnigent--file-completion-cache
           (make-hash-table :test 'equal))
          event)
      (puthash
       "current"
       '(((id . "worker") (title . "Check tests")))
       omnigent-sessions--children)
      (puthash
       "" '(((name . "README.md"))) omnigent--file-completion-cache)
      (insert "Ask @")
      (let* ((capf (omnigent--file-capf))
             (candidates (all-completions "@" (nth 2 capf)))
             (exit (plist-get (nthcdr 3 capf) :exit-function))
             (worker "@Check tests (subagent: worker)")
             (peer "@Fix CI (session: peer)"))
        (should (member "@README.md" candidates))
        (should (member worker candidates))
        (should (member peer candidates))
        (should (= (length candidates) 3))
        (delete-char -1)
        (insert worker)
        (funcall exit worker 'finished)
        (insert " and @Fix")
        (let ((completion-at-point-functions '(omnigent--file-capf))
              (completion-in-region-function #'completion--in-region)
              (completion-cycle-threshold nil))
          (completion-at-point))
        (should
         (get-text-property (1- (point)) 'omnigent-session-mention))
        (insert " to compare notes."))
      (cl-letf (((symbol-function
                  'omnigent-transport-post-session-event)
                 (lambda (_id payload _callback)
                   (setq event payload))))
        (omnigent-conversation-send))
      (let* ((entry omnigent-conversation--sending)
             (content (alist-get 'content entry)))
        (should
         (equal
          (alist-get "text"
                     (aref
                      (alist-get
                       "content"
                       (alist-get "data" event nil nil #'equal)
                       nil
                       nil
                       #'equal)
                      0)
                     nil nil #'equal)
          content))
        (should
         (string-prefix-p
          (concat
           "Ask [Session: \"Check tests\" id=worker subagent=yes] and "
           "[Session: \"Fix CI\" id=peer subagent=no] to compare notes.\n\n"
           "[Tagged sessions: read with sys_session_get_history;")
          content))
        (should (equal (alist-get 'draft entry) (buffer-string)))))))

(ert-deftest omnigent-conversation-displays-session-mention-buttons ()
  "Open mention buttons and delete a composer mention as one segment."
  (let* ((marker "[Session: \"Check tests\" id=worker subagent=yes]")
         (message (concat "Ask " marker "."))
         (wire-text
          (concat
           message
           "\n\n"
           omnigent-conversation--session-mention-hint))
         opened)
    (with-temp-buffer
      (let ((omnigent-conversation--prompt-start (point-min)))
        (insert (omnigent-conversation--mention-text message))
        (goto-char (1- (point-max)))
        (omnigent-conversation--markdown-apply
         (point-min) (point-max) nil)
        (should
         (equal
          (get-text-property (1- (point)) 'display) "@Check tests"))
        (omnigent-conversation-delete-backward 1)
        (should (equal (buffer-string) "Ask ."))))
    (with-temp-buffer
      (omnigent-conversation--item
       "msg"
       `((type . "message")
         (role . "user")
         (content . ,wire-text))
       nil)
      (omnigent-conversation--markdown-apply
       (point-min) (point-max) t)
      (should
       (equal (buffer-string) (concat "You:\n" message "\n\n")))
      (goto-char (point-min))
      (search-forward "[Session:")
      (should
       (equal (get-text-property (point) 'display) "@Check tests"))
      (cl-letf (((symbol-function 'omnigent-conversation-open)
                 (lambda (id title) (setq opened (cons id title)))))
        (button-activate (button-at (point))))
      (should (equal opened '("worker" . "Check tests"))))))

(defmacro omnigent-conversation-test--with-workspace-copy
    (bytes writes &rest body)
  "Run BODY in a workspace copy of BYTES and record uploads in WRITES.
Each upload pushes (ID PATH BYTES ETAG CALLBACK) onto WRITES."
  (declare (indent 2))
  `(let (opened
         ,writes)
     (unwind-protect
         (cl-letf (((symbol-function 'omnigent-workspace-read-file)
                    (lambda (_id _path callback)
                      (funcall callback 200 ,bytes)))
                   ((symbol-function 'omnigent-workspace-write-file)
                    (lambda (&rest args) (push args ,writes)))
                   ((symbol-function 'pop-to-buffer)
                    (lambda (buffer &rest _) (setq opened buffer))))
           (with-temp-buffer
             (omnigent--workspace-open-file "session" "src/file.txt"))
           (with-current-buffer opened
             ,@body))
       (when (buffer-live-p opened)
         (with-current-buffer opened
           (set-buffer-modified-p nil))
         (kill-buffer opened)))))

(ert-deftest omnigent-workspace-save-uploads-copy ()
  "Saving a copy uploads the saved bytes against the downloaded ETag."
  (let ((remote "one\n"))
    (omnigent-conversation-test--with-workspace-copy remote writes
      (goto-char (point-max))
      (insert "two\n")
      (save-buffer)
      (should (= (length writes) 1))
      (pcase-let ((`(,id ,path ,bytes ,etag ,callback) (car writes)))
        (should
         (equal
          (list id path bytes)
          '("session" "src/file.txt" "one\ntwo\n")))
        (should (equal etag (omnigent-workspace-etag "one\n")))
        (setq remote bytes)
        (funcall callback 200 nil))
      (should-not (buffer-modified-p))
      (insert "three\n")
      (save-buffer)
      (should
       (equal
        (nth 3 (car writes))
        (omnigent-workspace-etag "one\ntwo\n"))))))

(ert-deftest omnigent-workspace-save-merges-independent-edits ()
  "Save both edits against the latest remote version."
  (let ((remote "first\nmiddle\nlast\n"))
    (omnigent-conversation-test--with-workspace-copy remote writes
      (insert "local ")
      (setq remote "first\nmiddle\nremote last\n")
      (save-buffer)
      (should
       (equal (buffer-string) "local first\nmiddle\nremote last\n"))
      (should (equal (nth 2 (car writes)) (buffer-string)))
      (should
       (equal
        (nth 3 (car writes)) (omnigent-workspace-etag remote))))))

(ert-deftest omnigent-workspace-save-resolves-conflict ()
  "Keep conflicts local and accept a resolution different from the server."
  (let ((remote "original\n"))
    (omnigent-conversation-test--with-workspace-copy remote writes
      (insert "local ")
      (setq remote "remote\n")
      (should-error (save-buffer) :type 'user-error)
      (should (bound-and-true-p smerge-mode))
      (should (looking-at "<<<<<<< Local"))
      (should (buffer-modified-p))
      (should-error (save-buffer) :type 'user-error)
      (should-not writes)
      (smerge-keep-upper)
      (save-buffer)
      (should (equal (nth 2 (car writes)) "local original\n"))
      (should
       (equal
        (nth 3 (car writes)) (omnigent-workspace-etag remote))))))

(ert-deftest omnigent-workspace-save-without-git ()
  "Compare a changed server file without writing or uploading the edits."
  (let ((remote "one\n")
        compared)
    (omnigent-conversation-test--with-workspace-copy remote writes
      (insert "zero\n")
      (setq remote "other\n")
      (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
                ((symbol-function 'y-or-n-p) (lambda (_) t))
                ((symbol-function 'diff)
                 (lambda (old new _)
                   (setq compared
                         (mapcar
                          (lambda (buf)
                            (with-current-buffer buf
                              (buffer-string)))
                          (list old new))))))
        (should-error (save-buffer) :type 'user-error))
      (should (equal compared '("other\n" "zero\none\n")))
      (should (buffer-modified-p))
      (should-not writes))))

(ert-deftest omnigent-workspace-save-conflict-keeps-edits ()
  "A server conflict keeps the buffer modified and the ETag unchanged."
  (omnigent-conversation-test--with-workspace-copy "one\n" writes
    (insert "zero\n")
    (save-buffer)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (_) nil)))
      (funcall (nth 4 (car writes)) 412 nil))
    (should (buffer-modified-p))
    (should (equal (buffer-string) "zero\none\n"))
    (should (equal omnigent--workspace-file-base "one\n"))))

(ert-deftest omnigent-workspace-save-during-upload-uploads-again ()
  "A save during an upload sends the latest bytes after the upload ends."
  (omnigent-conversation-test--with-workspace-copy "a\n" writes
    (insert "b\n")
    (save-buffer)
    (insert "c\n")
    (save-buffer)
    (should (= (length writes) 1))
    (funcall (nth 4 (car writes)) 200 nil)
    (should (= (length writes) 2))
    (pcase-let ((`(_ _ ,bytes ,etag _) (car writes)))
      (should (equal bytes "b\nc\na\n"))
      (should (equal etag (omnigent-workspace-etag "b\na\n"))))))

(ert-deftest omnigent-workspace-save-refuses-stale-connection ()
  "A copy from an earlier server connection is not uploaded."
  (omnigent-conversation-test--with-workspace-copy "a\n" writes
    (let ((omnigent-transport--generation
           (1+ omnigent-transport--generation)))
      (insert "b\n")
      (save-buffer)
      (should-not writes)
      (should (buffer-modified-p)))))
