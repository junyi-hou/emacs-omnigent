;;; omnigent-integration-elicitation-test.el --- Answer live requests -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'wid-edit)

(defun omnigent-integration--answer-request
    (session-id
     request-id title params label expected &optional fill mirror)
  "Answer REQUEST-ID owned by SESSION-ID in the current buffer.
TITLE and PARAMS describe the request.  Click LABEL and compare the
verdict with EXPECTED.  Call FILL to enter answers, if supplied.
Check that MIRROR also receives and clears the request, if supplied."
  (let*
      ((path (format "/v1/sessions/%s" session-id))
       (request-path (concat path "/elicitations/" request-id))
       (params (append `((mode . "form") (message . ,title)) params))
       (draft-offset (- (point-max) (point)))
       result
       ;; This hook holds the request open and returns the actual verdict.
       (response
        (let ((url-request-method "POST")
              (url-request-extra-headers
               '(("Content-Type" . "application/json")))
              (url-request-data
               (json-encode
                `((elicitation_id . ,request-id)
                  (params . ,params)))))
          (url-retrieve (concat
                         omnigent-server-url
                         path
                         "/hooks/antigravity-elicitation-request")
                        (lambda (status)
                          (unwind-protect
                              (setq result
                                    (if (or (plist-get status :error)
                                            (not
                                             (eq
                                              url-http-response-status
                                              200)))
                                        (list
                                         status
                                         url-http-response-status)
                                      (goto-char
                                       url-http-end-of-headers)
                                      (json-parse-buffer
                                       :object-type 'alist)))
                            (kill-buffer (current-buffer))))
                        nil t t))))
    (unwind-protect
        (progn
          (dolist (buffer (delq nil (list (current-buffer) mirror)))
            (with-current-buffer buffer
              (omnigent-integration--wait
               (lambda ()
                 (omnigent-integration--message-position
                  (concat "> " title))))))
          (should (= (- (point-max) (point)) draft-offset))
          (should
           (string-suffix-p "> Unsent release draft" (buffer-string)))
          (should
           (equal
            "pending"
            (alist-get
             'status (omnigent-integration--get-json request-path))))
          (when fill
            (funcall fill))
          (let ((button
                 (seq-find
                  (lambda (widget)
                    (and (widget-get widget :response-action)
                         (equal (widget-value widget) label)))
                  omnigent-conversation--widgets)))
            (should button)
            (widget-apply button :action))
          (omnigent-integration--wait (lambda () result))
          (dolist (entry expected)
            (should
             (equal (alist-get (car entry) result) (cdr entry))))
          (dolist (buffer (delq nil (list (current-buffer) mirror)))
            (with-current-buffer buffer
              (omnigent-integration--wait
               (lambda ()
                 (not
                  (omnigent-integration--message-position title))))))
          (should
           (equal
            "resolved"
            (alist-get
             'status (omnigent-integration--get-json request-path))))
          (should (= (- (point-max) (point)) draft-offset))
          (should
           (string-suffix-p
            "> Unsent release draft" (buffer-string))))
      (when (buffer-live-p response)
        (kill-buffer response)))))

(defun omnigent-integration--elicitation-field (name)
  "Return the request field widget named NAME."
  (let ((field
         (seq-find
          (lambda (widget)
            (equal (widget-get widget :field-name) name))
          omnigent-conversation--widgets)))
    (should field)
    field))

(ert-deftest omnigent-integration-elicitation ()
  "Answer live approvals and questions, including requests mirrored from a child."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Elicitation journey"))
                    (parent
                     (omnigent-integration--open-session-row id))
                    (approval
                     '((policy_name . "integration_approval")))
                    child-id
                    child)
               (omnigent-transport-request
                "POST" "/v1/sessions"
                (lambda (status body)
                  (should (omnigent-transport-success-p status))
                  (setq child-id (alist-get 'id body)))
                `((agent_id
                   .
                   ,(alist-get
                     'id
                     (seq-find
                      (lambda (agent)
                        (equal
                         (alist-get 'name agent) "codex-native-ui"))
                      (alist-get
                       'data
                       (omnigent-integration--get-json
                        "/v1/agents")))))
                  (parent_session_id . ,id)
                  (title . "Elicitation child")))
               (omnigent-integration--wait (lambda () child-id))
               (omnigent-conversation-open child-id)
               (setq child (omnigent-sessions-buffer child-id))
               (with-current-buffer child
                 (omnigent-integration--wait
                  #'omnigent-conversation-ready-p)
                 (goto-char (point-max))
                 (insert "Unsent release draft"))
               (with-current-buffer parent
                 (goto-char (point-max))
                 (insert "Unsent release draft")
                 (backward-char 5)
                 (ert-info
                  ("Accept and decline standard requests")
                  (omnigent-integration--answer-request
                   id
                   "elicit_integration_accept"
                   "Prepare the release?"
                   approval
                   "Approve"
                   '((action . "accept")))
                  (omnigent-integration--answer-request
                   id
                   "elicit_integration_decline"
                   "Publish the draft?"
                   approval
                   "Decline"
                   '((action . "decline"))))
                 (ert-info
                  ("Submit a schema answer")
                  (omnigent-integration--answer-request
                   id
                   "elicit_integration_schema"
                   "Which branch should I use?"
                   '((requestedSchema
                      .
                      ((type . "object")
                       (required . ["branch"])
                       (properties
                        .
                        ((branch
                          .
                          ((type . "string")
                           (title . "Release branch"))))))))
                   "Submit"
                   '((action . "accept")
                     (content . ((branch . "release/2.4"))))
                   (lambda ()
                     (save-excursion
                       (goto-char
                        (widget-field-start
                         (omnigent-integration--elicitation-field
                          "branch")))
                       (insert "release/2.4")))))
                 (ert-info
                  ("Choose a persistence scope from the parent")
                  (omnigent-integration--answer-request
                   child-id
                   "elicit_integration_persist"
                   "Allow the release tool?"
                   '((policy_name . "codex_native_mcp_elicitation")
                     (_meta
                      .
                      ((codex_approval_kind . "mcp_tool_call")
                       (persist . ["session" "always"]))))
                   "Always allow"
                   '((action . "accept")
                     (_meta . ((persist . "always"))))
                   (lambda ()
                     (should
                      (member
                       "Approve for this session"
                       (mapcar
                        #'widget-value
                        omnigent-conversation--widgets))))
                   child)))
               (with-current-buffer child
                 (ert-info
                  ("Select an option and enter a custom answer from the child")
                  (omnigent-integration--answer-request
                   child-id
                   "elicit_integration_question"
                   "Plan the release"
                   '((policy_name . "codex_native_request_user_input")
                     (ask_user_question
                      .
                      ((questions
                        .
                        [((id . "branch")
                          (question . "Pick a branch")
                          (isOther . :json-false)
                          (options
                           .
                           [((label . "main")) ((label . "stable"))]))
                         ((id . "notes")
                          (question . "Which notes?") (isOther . t)
                          (options
                           . [((label . "Default notes"))]))]))))
                   "Submit"
                   '((action . "accept")
                     (content
                      .
                      ((branch . "stable") (notes . "Custom notes"))))
                   (lambda ()
                     (let ((branch
                            (omnigent-integration--elicitation-field
                             "branch"))
                           (notes
                            (omnigent-integration--elicitation-field
                             "notes")))
                       (widget-apply
                        (nth 2 (widget-get branch :buttons))
                        :action)
                       (widget-apply
                        (car (last (widget-get notes :buttons)))
                        :action)
                       (save-excursion
                         (goto-char
                          (widget-field-start
                           (car (last (widget-get notes :children)))))
                         (insert "Custom notes"))))
                   parent)))))
         (omnigent-disconnect))))))

;;; omnigent-integration-elicitation-test.el ends here
