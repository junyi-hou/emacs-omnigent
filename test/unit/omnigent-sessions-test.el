;;; omnigent-sessions-test.el --- Session state checks -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-create-routing-capabilities ()
  "Enable routing by default only on servers that support it."
  (let ((omnigent-session-default-smart-routing t)
        (info '((smart_routing_enabled . t))))
    (should-not (omnigent--create-routing nil))
    (should-not
     (omnigent--create-routing
      '((smart_routing_enabled . :json-false))))
    (should-not
     (omnigent--create-routing
      '((smart_routing_enabled . t)
        (smart_routing_sources (external . :json-false)))))
    (should (eq (omnigent--create-routing info) 'on))
    (let ((omnigent-session-default-smart-routing nil))
      (should (eq (omnigent--create-routing info) 'off)))))

(ert-deftest omnigent-create-routing-request ()
  "Route the first message and send it once after creation."
  (let* ((draft
          (list
           omnigent-transport--generation
           '(routing . on)
           '(automatic_approval . :json-false)
           '(routing_agent . "wrapper")
           '(agent_reference . "fixed")
           '(model_override . "fixed")))
         (omnigent--create-draft draft)
         (buffer (current-buffer))
         sent)
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) "Fix it"))
              ((symbol-function 'omnigent-sessions--created) #'ignore)
              ((symbol-function 'omnigent-sessions-buffer)
               (lambda (_) buffer))
              ((symbol-function 'omnigent--conversation-message)
               (lambda (text &rest _) (push text sent)))
              ((symbol-function 'omnigent-sessions--submit-create)
               (lambda (_ fields callback)
                 (should
                  (equal (alist-get 'agent_id fields) "wrapper"))
                 (should
                  (equal (alist-get 'harness_override fields) "auto"))
                 (should
                  (equal
                   (alist-get
                    'cost_control_mode_override fields)
                   "on"))
                 (should
                  (equal
                   (alist-get
                    'smart_routing_message fields)
                   "Fix it"))
                 (should-not (assq 'automatic_approval fields))
                 (should-not (assq 'model_override fields))
                 (should-not (assq 'routing fields))
                 (funcall callback 200 '((id . "new"))))))
      (omnigent--create-send draft t)
      (should (equal sent '("Fix it")))
      (should
       (equal (alist-get 'model_override (cdr draft)) "fixed")))))

(ert-deftest omnigent-session-display-pull-requests ()
  "Prefer regular descendants for shared PRs and ignore side chats."
  (let ((omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--side-chats (make-hash-table :test 'equal))
        (omnigent-session--family-members nil)
        (omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (parent '((id . "parent")))
        (chat '((id . "chat") (omnigent-side-chat . t)))
        (shared '((url . "a/pull/1") (number . 1)))
        (other '((url . "b/pull/1") (number . 1))))
    (puthash "parent" '(((id . "child"))) omnigent-sessions--children)
    (puthash "child" (list chat) omnigent-sessions--side-chats)
    (puthash "child" '(((id . "nested"))) omnigent-sessions--children)
    (puthash
     "parent" (list shared other) omnigent-session--pull-requests)
    (puthash
     "chat" (list shared other) omnigent-session--pull-requests)
    (should-not (omnigent-session--display-pull-requests chat))
    (should-not (omnigent-session--session-branch-p "chat"))
    (puthash
     "nested"
     (list (cons '(state . "open") shared))
     omnigent-session--pull-requests)
    (should
     (equal
      (omnigent-session--display-pull-requests parent) (list other)))
    (should
     (omnigent-session--display-pull-requests '((id . "nested"))))
    (remhash "nested" omnigent-session--pull-requests)
    (should
     (equal
      (omnigent-session--display-pull-requests parent)
      (list shared other)))))

(ert-deftest omnigent-session-create-project-repository ()
  "Offer recent and project repositories, and skip lookup with a prefix."
  (let* ((omnigent-sessions-projects
          '(((config
              (repository
               (url . "https://github.com/Team/Repo.git"))))
            ((config
              (repository (url . "git@github.com:me/project.git"))))
            ((config))))
         (input "team/repo")
         (recent
          (cons
           "team/repo"
           (mapcar
            (lambda (n) (format "me/repo%d" n))
            (number-sequence 1 19))))
         (repositories (append recent '("me/project")))
         (status 200)
         (lookups 0)
         payload)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt choices)
                 (should
                  (equal (all-completions "" choices) repositories))
                 input))
              ((symbol-function 'read-string)
               (lambda (_prompt) "Project"))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (pcase (list method path)
                   ('("GET" "/v1/connections/github/repos")
                    (cl-incf lookups)
                    (funcall callback
                             status
                             `((connected . t)
                               (repos
                                .
                                ,(vconcat
                                  (mapcar
                                   (lambda (name)
                                     `((full_name . ,name)))
                                   (append recent '("me/old"))))))))
                   ('("POST" "/v1/projects") (setq payload data))
                   (_ (ert-fail (list method path)))))))
      (omnigent-session-create-project)
      (should
       (equal
        payload
        '(("name" . "Project")
          ("config" .
           (("repository" .
             (("url" . "https://github.com/team/repo"))))))))
      (setq
       input "git@github.com:me/manual.git"
       status 404
       repositories '("Team/Repo" "me/project"))
      (omnigent-session-create-project)
      (should
       (equal
        payload
        '(("name" . "Project")
          ("config" .
           (("repository" .
             (("url" . "https://github.com/me/manual"))))))))
      (setq
       input "unknown"
       payload nil)
      (should-error
       (omnigent-session-create-project)
       :type 'user-error)
      (should-not payload)
      (omnigent-session-create-project '(4))
      (should (= lookups 3))
      (should (equal payload '(("name" . "Project")))))))

(ert-deftest omnigent-generate-session-title-requests-shortest-title
    ()
  "Ask the agent to make the session title as short as possible."
  (cl-letf (((symbol-function 'omnigent--action-target)
             (lambda () '("session" . "Old title")))
            ((symbol-function 'omnigent-side-chat-ask)
             (lambda (_id prompt _callback)
               (should
                (string-match-p
                 "Make the title as short as possible\\." prompt)))))
    (omnigent-generate-session-title)))

(ert-deftest omnigent-session-render-preserves-row-across-refresh ()
  "Keep the selected row or prefer its surviving successor to its predecessor."
  (with-temp-buffer
    (let ((buffer (current-buffer))
          (rows
           (copy-tree
            '(((id . "first") (updated_at . 3))
              ((id . "second") (updated_at . 2))
              ((id . "third") (updated_at . 1)))))
          (omnigent-sessions-projects nil)
          (omnigent-sessions--project-lists
           (make-hash-table :test 'equal))
          (omnigent-sessions--project-more
           (make-hash-table :test 'equal))
          (omnigent-session--pull-requests
           (make-hash-table :test 'equal))
          (omnigent-session--expanded-sessions '("second")))
      (cl-letf (((symbol-function 'get-buffer)
                 (let ((get-buffer (symbol-function 'get-buffer)))
                   (lambda (name)
                     (if (equal name "*omnigent-sessions*")
                         buffer
                       (funcall get-buffer name)))))
                ((symbol-function 'omnigent-sessions-visible)
                 (lambda () rows))
                ((symbol-function 'omnigent-sessions-children)
                 #'ignore))
        (puthash
         "second"
         '(((url . "pr-1") (number . 1))
           ((url . "pr-2") (number . 2)))
         omnigent-session--pull-requests)
        (omnigent-session-render)
        (forward-line 3)
        (setf (alist-get 'updated_at (nth 1 rows)) 4)
        (omnigent-session-render)
        (should
         (equal
          (get-text-property
           (point) 'omnigent-session-resource)
          '("second" . "pr-1")))
        (puthash
         "second"
         '(((url . "pr-2") (number . 2)))
         omnigent-session--pull-requests)
        (omnigent-session-render)
        (should
         (equal
          (get-text-property
           (point) 'omnigent-session-resource)
          '("second" . "pr-2")))
        (remhash "second" omnigent-session--pull-requests)
        (setq rows
              '(((id . "first") (updated_at . 3))
                ((id . "third") (updated_at . 1))))
        (omnigent-session-render)
        (should
         (equal
          (get-text-property (point) 'omnigent-session-id) "first"))
        (forward-line 1)
        (setq rows (butlast rows))
        (omnigent-session-render)
        (should
         (equal
          (get-text-property (point) 'omnigent-session-id) "first"))
        (save-window-excursion
          (let ((window (split-window)))
            (set-window-buffer window buffer)
            (set-window-point window (point))
            (goto-char (point-min))
            (omnigent-session-render)
            (should
             (equal
              (get-text-property
               (window-point window) 'omnigent-session-id)
              "first"))))))))

(ert-deftest omnigent-sessions-fork-and-launch ()
  "Send fork options and launch a worktree on the source host."
  (let (requests
        opened)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        method path callback &optional data)
                 (push (list method path data) requests)
                 (funcall callback
                          201
                          '((id . "fork") (title . "Fork")))))
              ((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent--created)
               (lambda (session) (setq opened session))))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-session-id "source"
         omnigent-conversation-host-id "host"
         omnigent-conversation-header-data '((workspace . "/repo")))
        (cl-letf (((symbol-function 'omnigent--create-menu) #'ignore))
          (omnigent-conversation-fork t)
          (should-not requests)
          (setf
           (alist-get
            'worktree_selection (cdr omnigent--create-draft))
           '("/repo" (branch_name . "feature") (base_branch . "main"))
           (alist-get 'up_to_response_id (cdr omnigent--create-draft)) "resp")
          (omnigent--create-submit)))
      (setq requests (nreverse requests))
      (should (equal (cadar requests) "/v1/sessions/source/fork"))
      (should
       (equal
        (nth 2 (car requests)) '(("up_to_response_id" . "resp"))))
      (should (equal (cadr (cadr requests)) "/v1/hosts/host/runners"))
      (should
       (equal
        (nth 2 (cadr requests))
        '(("session_id" . "fork")
          ("workspace" . "/repo")
          ("git" (branch_name . "feature") (base_branch . "main")))))
      (should (equal (alist-get 'id opened) "fork")))))

(ert-deftest omnigent-sessions-managed-quick-fork-reuses-workspace ()
  "Launch a managed quick fork on the source sandbox and workspace."
  (let (launched)
    (cl-letf (((symbol-function 'omnigent--create-read-profile)
               (lambda (&rest _)
                 (ert-fail "Quick fork requested a sandbox profile")))
              ((symbol-function 'omnigent-sessions-fork)
               (lambda (id options callback)
                 (should (equal id "source"))
                 (should-not options)
                 (funcall callback 201 '((id . "fork")))))
              ((symbol-function 'omnigent-sessions-launch-fork)
               (lambda (id host workspace branch _callback)
                 (setq launched (list id host workspace branch)))))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-session-id "source"
         omnigent-conversation--managed t
         omnigent-conversation-host-id "sandbox"
         omnigent-conversation-header-data '((workspace . "/repo")))
        (omnigent-conversation-fork nil))
      (should (equal launched '("fork" "sandbox" "/repo" nil))))))

(ert-deftest omnigent-sessions-managed-fork-opens-during-provisioning
    ()
  "A managed fork opens by ID and lets the server launch its runner."
  (let (opened
        options)
    (cl-letf (((symbol-function 'omnigent--create-read-profile)
               (lambda (_draft callback &rest _options)
                 (funcall callback)))
              ((symbol-function 'omnigent-sessions-fork)
               (lambda (id data callback)
                 (should (equal id "source"))
                 (setq options data)
                 (funcall callback 201 '((id . "fork")))))
              ((symbol-function 'omnigent-sessions-launch-fork)
               (lambda (&rest _)
                 (ert-fail "Managed fork launched a host runner")))
              ((symbol-function 'omnigent--create-menu) #'ignore)
              ((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent--created)
               (lambda (session) (setq opened session))))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-session-id "source"
         omnigent-conversation--managed t)
        (omnigent-conversation-fork t)
        (omnigent--create-submit))
      (should (equal options '(("host_type" . "managed"))))
      (should (equal (alist-get 'id opened) "fork"))
      (should
       (equal
        (alist-get
         'stage (alist-get 'sandbox_status opened))
        "provisioning")))))

(ert-deftest omnigent-sessions-fork-uses-create-menu ()
  "Open the creation menu with fork defaults and fork-only choices."
  (let (menu)
    (cl-letf (((symbol-function 'omnigent--create-menu)
               (lambda () (setq menu t)))
              ((symbol-function 'completing-read)
               (lambda (prompt choices &rest _)
                 (should (equal prompt "Fork through response: "))
                 (should (equal choices '("Full history" "resp")))
                 "resp")))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-session-id "source"
         omnigent-conversation-host-id "host"
         omnigent-conversation-header-data '((workspace . "/repo"))
         omnigent-conversation--items (make-hash-table :test 'equal))
        (puthash
         "item"
         '((response_id . "resp"))
         omnigent-conversation--items)
        (omnigent-conversation-fork t)
        (should menu)
        (should (omnigent--create-fork-p))
        (should
         (equal
          (alist-get
           'worktree_selection (cdr omnigent--create-draft))
          '("/repo")))
        (should
         (equal
          (omnigent--create-label
           'model_override "Model ID")
          "Model ID (Inherit)"))
        (should
         (equal
          (omnigent--create-label 'title "Title")
          "Title (Server default)"))
        (omnigent--create-history)
        (should
         (equal
          (alist-get
           'up_to_response_id (cdr omnigent--create-draft))
          "resp"))))))

(ert-deftest omnigent-sessions-fork-agent-can-inherit ()
  "Clear the fork agent and its overrides when the source agent is chosen."
  (let ((omnigent--create-draft
         (cons
          omnigent-transport--generation
          '((fork_source . "source")
            (agent_id . "other")
            (model_override . "model")
            (host_id . "host")
            (workspace . "/repo")))))
    (cl-letf (((symbol-function 'omnigent--create-open-menu) #'ignore)
              ((symbol-function 'omnigent-sessions--read-agent)
               (lambda (_generation callback inherit &rest _)
                 (should (equal inherit "Source agent"))
                 (funcall callback 'inherit))))
      (omnigent--create-agent))
    (should-not (alist-get 'agent_id (cdr omnigent--create-draft)))
    (should-not
     (alist-get 'model_override (cdr omnigent--create-draft)))
    (should
     (equal
      (alist-get 'host_id (cdr omnigent--create-draft)) "host"))))

(ert-deftest omnigent-sessions-fork-launch-failure ()
  "Report the created fork ID when runner launch fails."
  (let (reported)
    (cl-letf (((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent-sessions--error)
               (lambda (action _status &optional _body)
                 (setq reported action)))
              ((symbol-function 'omnigent--created)
               (lambda (_session) (ert-fail "Opened failed fork"))))
      (omnigent--fork-launched '((id . "fork")) 400 "failed")
      (should (string-match-p "fork" reported)))))

(ert-deftest omnigent-sessions-lists-all-side-chat-pages ()
  "Fetch saved side chats through every cursor and mark them for reopening."
  (let ((omnigent-sessions--side-chats (make-hash-table :test 'equal))
        (omnigent-sessions--side-chat-requests
         (make-hash-table :test 'equal))
        paths)
    (cl-letf (((symbol-function 'omnigent-session-render) #'ignore)
              ((symbol-function 'omnigent-transport--request)
               (lambda (id method path callback)
                 (should (equal id "source"))
                 (should (equal method "GET"))
                 (push path paths)
                 (funcall callback
                          200
                          (if (cdr paths)
                              '((data . [((id . "second"))]))
                            '((data . [((id . "first"))])
                              (has_more . t)
                              (last_id . "first")))))))
      (omnigent-sessions--refresh-side-chats "source"))
    (should
     (equal
      (nreverse paths)
      '("/v1/sessions/source/side_chats"
        "/v1/sessions/source/side_chats?after=first")))
    (should
     (equal
      (mapcar
       (lambda (row) (alist-get 'id row))
       (gethash "source" omnigent-sessions--side-chats))
      '("first" "second")))
    (should
     (alist-get
      'omnigent-side-chat (omnigent-sessions-row "second")))))

(ert-deftest omnigent-sessions-side-chat-shares-runner ()
  "Create a side chat and bind it to the runner from the source snapshot."
  (let (requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id method path callback &optional data)
                 (push (list method path data) requests)
                 (pcase method
                   ("GET"
                    (funcall callback 200 '((runner_id . "runner"))))
                   ("POST" (funcall callback 201 '((id . "side"))))
                   ("PATCH" (funcall callback 200 nil))))))
      (omnigent-sessions-side-chat
       "source"
       (lambda (status body) (setq result (cons status body)))))
    (should
     (equal
      (nreverse requests)
      '(("GET" "/v1/sessions/source?include_items=false" nil)
        ("POST"
         "/v1/sessions/source/fork"
         (("side_chat" . t) ("title" . "Side chat")))
        ("PATCH" "/v1/sessions/side" (("runner_id" . "runner"))))))
    (should (equal result '(200 (id . "side"))))))

(ert-deftest omnigent-generate-session-title-waits-for-native-turn ()
  "Rename the source once the matching side chat turn completes."
  (let (event
        snapshot
        state
        stopped
        posted
        updates)
    (cl-letf (((symbol-function 'omnigent--action-target)
               (lambda () '("source" . "Old title")))
              ((symbol-function 'omnigent-sessions-side-chat)
               (lambda (id callback)
                 (should (equal id "source"))
                 (funcall callback 200 '((id . "child")))))
              ((symbol-function
                'omnigent-transport-start-session-stream)
               (lambda (id
                        on-event
                        on-snapshot
                        _error
                        _connect
                        on-state
                        skip-history
                        &optional
                        _retry-predicate)
                 (should (equal id "child"))
                 (should skip-history)
                 (setq
                  event on-event
                  snapshot on-snapshot
                  state on-state)
                 'stream))
              ((symbol-function
                'omnigent-transport-post-session-event)
               (lambda (id _event callback)
                 (push id posted)
                 (funcall callback 202 nil)))
              ((symbol-function
                'omnigent-transport-stop-session-stream)
               (lambda (stream) (push stream stopped)))
              ((symbol-function 'omnigent-transport--request)
               (lambda (id method _path callback body)
                 (push (list id method body) updates)
                 (funcall callback 200 nil)))
              ((symbol-function 'omnigent-session-refresh) #'ignore))
      (omnigent-generate-session-title)
      (unwind-protect
          (progn
            (funcall snapshot
                     200
                     '((sandbox_status . ((stage . "starting")))))
            (should-not posted)
            (funcall state 'connected)
            (should-not posted)
            (funcall event
                     "session.sandbox_status"
                     '((stage . "ready")))
            (should (equal posted '("child")))
            (funcall event
                     "session.status"
                     '((status . "running") (response_id . "native")))
            (funcall event
                     "response.completed"
                     '((response
                        . ((id . "delivery") (output . [])))))
            (funcall event
                     "response.output_item.done"
                     '((item
                        .
                        ((type . "message")
                         (response_id . "native")
                         (data
                          .
                          ((role . "assistant")
                           (content . " New title ")))))))
            (funcall event
                     "response.output_item.done"
                     '((item
                        .
                        ((type . "message")
                         (role . "assistant")
                         (response_id . "other")
                         (content . "Wrong")))))
            (should-not updates)
            (funcall event
                     "session.status"
                     '((status . "idle") (response_id . "native")))
            (should
             (equal
              updates
              '(("source" "PATCH" (("title" . "New title"))))))
            (should (equal stopped '(stream))))
        (funcall state 'disconnected)))))

(ert-deftest omnigent-conversation-side-chat-captures-display-action
    ()
  "Return a hidden buffer even after the caller's let binding ends."
  (let (finish
        result)
    (with-temp-buffer
      (let ((side (current-buffer)))
        (cl-letf (((symbol-function 'omnigent-sessions-side-chat)
                   (lambda (_id callback) (setq finish callback)))
                  ((symbol-function 'omnigent--conversation-buffer)
                   (lambda (_id _title side-chat)
                     (should side-chat)
                     side))
                  ((symbol-function 'pop-to-buffer)
                   (lambda (&rest _)
                     (ert-fail "Displayed hidden side chat"))))
          (with-temp-buffer
            (setq major-mode 'omnigent-conversation-mode)
            (let ((omnigent-side-chat-display-action nil))
              (omnigent-conversation-side-chat
               (lambda (status body)
                 (setq result (cons status body))))))
          (funcall finish 201 '((id . "side")))
          (should (equal result (cons 201 side))))))))

(ert-deftest omnigent-conversation-side-chat-skips-skill-completion ()
  "Fetch the skill catalog on connect only for a regular conversation."
  (dolist (side-chat '(nil t new))
    (let ((omnigent--conversation-opening-side-chat side-chat)
          (omnigent-conversation--session-id "session")
          requested)
      (cl-letf (((symbol-function
                  'omnigent-transport-start-session-stream)
                 (lambda (_id
                          _event
                          _snapshot
                          _error
                          _connect
                          state
                          skip-history
                          _retry-predicate)
                   (should (eq skip-history (eq side-chat 'new)))
                   (funcall state 'connected)
                   nil))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method path _callback &optional _data)
                   (setq requested path))))
        (with-temp-buffer
          (omnigent-conversation-mode)
          (should
           (equal
            requested
            (unless side-chat
              "/v1/skills?session_id=session"))))))))

(ert-deftest omnigent-sessions-frames-and-watch-limit ()
  (let ((omnigent-sessions '(((id . "one") (title . "old"))))
        (omnigent-sessions--buffers nil)
        (omnigent-sessions-updates nil)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        (refreshes 0))
    (cl-letf (((symbol-function 'omnigent-session-refresh)
               (lambda () (cl-incf refreshes))))
      (omnigent-sessions--frame
       '((type . "changed")
         (items . [((id . "one") (title . "new"))])))
      (should
       (equal (alist-get 'title (car omnigent-sessions)) "new"))
      (omnigent-sessions--frame
       '((type . "changed") (items . [((id . "child"))])))
      (should (= refreshes 1))
      (omnigent-sessions--frame '((type . "removed") (ids . ["one"])))
      (should-not omnigent-sessions)
      (let ((buffers
             (cl-loop
              for
              n
              below
              501
              collect
              (generate-new-buffer (format " *session-%d*" n)))))
        (unwind-protect
            (progn
              (cl-loop
               for buffer in buffers for n from 0 below 500 do
               (omnigent-sessions-register-buffer
                (number-to-string n) buffer))
              (should-error
               (omnigent-sessions-register-buffer
                "501" (car (last buffers)))
               :type 'user-error)
              (kill-buffer (car buffers))
              (should (= (length omnigent-sessions--buffers) 499)))
          (mapc
           (lambda (buffer)
             (when (buffer-live-p buffer)
               (kill-buffer buffer)))
           buffers))))))

(ert-deftest
    omnigent-sessions-watch-reconciles-rest-results-across-sockets
    ()
  "Watch all known IDs and replace subscriptions when REST membership changes."
  (let ((omnigent-sessions nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-more
         (make-hash-table :test 'equal))
        (omnigent-sessions--refresh-number 1)
        (omnigent-sessions--refresh-live-rows nil)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        (omnigent-sessions--watched-ids nil)
        (omnigent-sessions--extra-updates nil)
        (omnigent-sessions--watch-limit 2)
        (omnigent-sessions-updates 'primary)
        watches
        stopped
        project-response)
    (cl-letf (((symbol-function 'omnigent-sessions--start-updates)
               (lambda () 'extra))
              ((symbol-function
                'omnigent-transport-set-session-updates-watch)
               (lambda (handle ids) (push (cons handle ids) watches)))
              ((symbol-function
                'omnigent-transport-stop-session-updates)
               (lambda (handle) (push handle stopped)))
              ((symbol-function 'omnigent-sessions-refresh-projects)
               #'ignore)
              ((symbol-function 'omnigent-transport-list-sessions)
               (lambda (callback &rest _)
                 (setq project-response callback))))
      (omnigent-sessions--refreshed
       1 200
       '((data . [((id . "a")) ((id . "b"))])))
      (should (equal watches '((primary "a" "b"))))
      (omnigent-sessions-fetch-project 'unassigned 10)
      (funcall project-response
               200
               '((data . [((id . "c") (title . "old"))])))
      (should (equal watches '((extra "c") (primary "a" "b"))))
      (omnigent-sessions-fetch-project 'unassigned 10)
      (omnigent-sessions--frame
       '((type . "changed")
         (items . [((id . "c") (title . "live"))])))
      (funcall project-response
               200
               '((data . [((id . "c") (title . "old"))])))
      (should
       (equal (alist-get 'title (omnigent-sessions-row "c")) "live"))
      (omnigent-sessions--frame '((type . "removed") (ids . ["c"])))
      (should-not (omnigent-sessions-row "c"))
      (should (equal stopped '(extra)))
      (omnigent-sessions--refreshed
       1 200
       '((data . [((id . "b")) ((id . "d"))])))
      (should (equal (car watches) '(primary "b" "d"))))))

(ert-deftest omnigent-sessions-refresh-and-create ()
  "Apply root-session data and create a session from the selected target."
  (let ((omnigent-sessions nil)
        (omnigent-sessions-truncated nil)
        (omnigent-sessions--refresh-number 0)
        (omnigent-sessions--refresh-state nil)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-open-hook nil)
        created
        post-data)
    (cl-letf (((symbol-function 'omnigent-sessions--read-workspace)
               (lambda (callback)
                 (funcall callback '("host-b" . "/srv/project"))))
              ((symbol-function 'omnigent-transport-list-sessions)
               (lambda (callback &optional project _limit)
                 (funcall callback
                          200
                          (if project
                              '((has_more . :json-false))
                            '((data
                               .
                               [((id . "root"))
                                ((id . "child")
                                 (parent_session_id . "root"))])
                              (has_more . t))))))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        method _path callback &optional data)
                 (if (equal method "GET")
                     (funcall callback
                              200
                              '((data
                                 .
                                 [((id . "agent")
                                   (name . "Agent"))])))
                   (setq post-data data)
                   (funcall callback 201 '((id . "new"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should (equal (mapcar #'car choices) '("Agent")))
                 "Agent"))
              ((symbol-function 'read-string) (lambda (&rest _) "")))
      (setq omnigent-sessions-open-hook
            (list (lambda (session) (setq created session))))
      (omnigent-session-refresh)
      (should omnigent-sessions-truncated)
      (should (= (length omnigent-sessions) 1))
      (omnigent-sessions-create)
      (should (equal (cdr (assoc "agent_id" post-data)) "agent"))
      (should (equal (cdr (assoc "host_id" post-data)) "host-b"))
      (should
       (equal (cdr (assoc "workspace" post-data)) "/srv/project"))
      (should (equal (alist-get 'id created) "new")))))

(ert-deftest omnigent-sessions-create-with-optional-parent ()
  "List active parents and submit a child on its runner."
  (let* ((omnigent--create-draft
          (list
           omnigent-transport--generation
           '(agent_id . "agent")
           '(host_type . "managed")
           '(sandbox_provider . "provider")))
         (selection "Recent [recent]")
         payload)
    (cl-letf (((symbol-function 'omnigent--create-menu) #'ignore)
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (if (equal method "GET")
                     (progn
                       (should
                        (equal
                         path
                         (concat
                          "/v1/sessions?limit=1000&sort_by=updated_at"
                          "&order=desc&kind=any&visibility=mine")))
                       (funcall callback
                                200
                                '((data
                                   .
                                   [((id . "recent")
                                     (title . "Recent"))
                                    ((id . "older")
                                     (title . "Older"))]))))
                   (should (equal path "/v1/sessions"))
                   (setq payload data))))
              ((symbol-function 'completing-read)
               (lambda (_ table &rest _args)
                 (should
                  (equal
                   (all-completions "" table)
                   '("None" "Recent [recent]" "Older [older]")))
                 (should
                  (eq
                   (completion-metadata-get
                    (completion-metadata "" table nil)
                    'display-sort-function)
                   'identity))
                 selection)))
      (should-not
       (alist-get 'parent_session_id (cdr omnigent--create-draft)))
      (omnigent--create-parent)
      (omnigent--create-submit)
      (should
       (equal (cdr (assoc "parent_session_id" payload)) "recent"))
      (should-not (assoc "host_type" payload))
      (should-not (assoc "sandbox_provider" payload))
      (setq selection "None")
      (omnigent--create-parent)
      (should-not
       (alist-get 'parent_session_id (cdr omnigent--create-draft)))
      (should (omnigent--create-managed-p)))))

(ert-deftest omnigent-sessions-create-from-project-heading ()
  "Inherit a project and allow the creation menu to change or clear it."
  (let ((omnigent-session-default-host-type "external")
        (omnigent-session-default-host "host")
        (omnigent-session-default-workspace "/repo")
        (omnigent-session-default-agent "Agent")
        (omnigent-sessions--project-catalog
         [((id . "project-2") (name . "Other project"))])
        (omnigent-sessions
         '(((id . "source") (project_id . "project-1"))))
        payload
        picked-workspace
        menu)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method path callback &optional data)
                 (cond
                  ((equal path "/v1/info")
                   (funcall callback 200 nil))
                  ((equal path "/v1/agents")
                   (funcall callback
                            200
                            '((data . [])
                              (has_more . t)
                              (last_id . "cursor"))))
                  ((equal path "/v1/agents?after=cursor")
                   (funcall callback
                            200
                            '((data
                               .
                               [((id . "agent") (name . "Agent"))]))))
                  ((equal
                    path "/v1/hosts/host/worktrees?path=%2Frepo")
                   (funcall callback 400 nil))
                  (t
                   (setq payload data)))))
              ((symbol-function 'omnigent-sessions--read-workspace)
               (lambda (callback &rest defaults)
                 (should-not defaults)
                 (setq picked-workspace t)
                 (funcall callback '("host" . "/repo"))))
              ((symbol-function 'omnigent-transport-get-session)
               (lambda (id callback)
                 (should (equal id "source"))
                 (funcall callback 200 '((id . "source")))))
              ((symbol-function 'omnigent--create-menu)
               (lambda () (setq menu omnigent--create-draft))))
      (with-temp-buffer
        (setq major-mode 'omnigent-session-mode)
        (insert
         (propertize "Project" 'omnigent-session-project "project-1"))
        (goto-char (point-min))
        (omnigent-sessions-create)
        (should picked-workspace)
        (should
         (equal (cdr (assoc "project_id" payload)) "project-1"))
        (should (equal (cdr (assoc "agent_id" payload)) "agent"))
        (should-not (assoc "agent_reference" payload))
        (omnigent-sessions-create '(4))
        (should
         (equal (alist-get 'project_id (cdr menu)) "project-1"))
        (remove-text-properties
         (point-min) (point-max) '(omnigent-session-project nil))
        (put-text-property
         (point-min) (point-max) 'omnigent-session-id "source")
        (omnigent-sessions-create '(4))
        (should
         (equal (alist-get 'project_id (cdr menu)) "project-1"))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) "Other project")))
          (omnigent--create-project))
        (omnigent--create-submit)
        (should
         (equal (cdr (assoc "project_id" payload)) "project-2"))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) "[Unassigned]")))
          (omnigent--create-project))
        (omnigent--create-submit)
        (should-not (assoc "project_id" payload))
        (put-text-property
         (point-min)
         (point-max)
         'omnigent-session-project
         'unassigned)
        (setq payload nil)
        (omnigent-sessions-create)
        (should-not (assoc "project_id" payload))))))

(ert-deftest omnigent-sessions-create-from-linked-pr-workspace ()
  "Use the main workspace and exclude source PRs on the new session."
  (let ((omnigent-session-default-host-type "external")
        (omnigent-session-default-host nil)
        (omnigent-session-default-workspace nil)
        (omnigent-session--pull-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions
         '(((id . "source")
            (host_id . "host")
            (workspace . "/pr-checkout")
            (project_id . "project")
            (pull_request (url . "https://example.com/pr/42")))))
        (status 201)
        payload
        unlinks)
    (puthash
     "source"
     '(((url . "https://example.com/pr/42"))
       ((url . "https://example.com/pr/43")))
     omnigent-session--pull-requests)
    (cl-letf (((symbol-function 'omnigent-sessions--read-agent)
               (lambda (_generation callback &rest _)
                 (funcall callback
                          '((id . "agent") (name . "Agent")))))
              ((symbol-function 'omnigent-sessions--created) #'ignore)
              ((symbol-function 'omnigent-transport--request)
               (lambda (id method path callback &optional data)
                 (cond
                  ((equal method "GET")
                   (should
                    (equal
                     path
                     "/v1/hosts/host/worktrees?path=%2Fpr-checkout"))
                   (funcall callback
                            200
                            '((data
                               .
                               [((path . "/main") (is_main . t))]))))
                  ((equal method "POST")
                   (progn
                     (should (equal path "/v1/sessions"))
                     (setq payload data)
                     (funcall callback status '((id . "new")))))
                  (t
                   (should (equal method "DELETE"))
                   (should (equal id "new"))
                   (push path unlinks)
                   (funcall callback 200 nil))))))
      (with-temp-buffer
        (setq major-mode 'omnigent-session-mode)
        (insert (propertize "Source" 'omnigent-session-id "source"))
        (goto-char (point-min))
        (omnigent-sessions-create)
        (should (equal (cdr (assoc "workspace" payload)) "/main"))
        (should (equal (cdr (assoc "project_id" payload)) "project"))
        (should-not (assoc "excluded_pull_requests" payload))
        (should
         (equal
          unlinks
          '("/v1/sessions/new/pull-requests?url=https%3A%2F%2Fexample.com%2Fpr%2F43"
            "/v1/sessions/new/pull-requests?url=https%3A%2F%2Fexample.com%2Fpr%2F42")))
        (setq
         unlinks nil
         status 500)
        (omnigent-sessions-create)
        (should-not unlinks)))))

(ert-deftest omnigent-sessions-file-host-choices ()
  "Only offer online hosts that match the file."
  (let ((omnigent-host-address-function
         (lambda (host)
           (if (equal (alist-get 'host_id host) "remote")
               "runner"
             "127.0.0.1")))
        (hosts [((host_id . "remote") (status . "online"))
                ((host_id . "one") (status . "online"))
                ((host_id . "two") (status . "online"))
                ((host_id . "off") (status . "offline"))])
        omnigent-workspace--host-records result failure
        (omnigent-transport--generation 1))
    (let ((omnigent-sessions-error-hook
           (list (lambda (message) (setq failure message)))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt choices &rest _)
                   (should (equal (mapcar #'cdr choices) '("one" "two")))
                   "two")))
        (dolist (mapping '("/ssh:runner:" local "/ssh:missing:"))
          (setq result nil)
          (omnigent-sessions--select-host
           1 (lambda (target) (setq result target))
           nil 200 (list (cons 'hosts hosts)) nil "/repo/" nil mapping)
          (cond
           ((eq mapping 'local) (should (equal result '("two" . "/repo/"))))
           ((equal mapping "/ssh:runner:")
            (should (equal result '("remote" . "/repo/"))))
           (t
            (should-not result)
            (should (string-match-p "matches the current buffer" failure)))))))))

(ert-deftest omnigent-sessions-create-from-file-uses-buffer-workspace
    ()
  "Send the project root or buffer directory without a server project."
  (let ((omnigent-session-default-host-type "managed")
        (omnigent-session-default-host nil)
        (omnigent-session-default-workspace "/configured")
        (omnigent-session-use-random-worktree t)
        root)
    (cl-letf (((symbol-function 'project-current)
               (lambda (&rest _) (and root (cons 'transient root))))
              ((symbol-function 'omnigent-sessions--read-workspace)
               (lambda (callback _session _host workspace _mapping)
                 (funcall callback (cons "host" workspace))))
              ((symbol-function 'omnigent-workspace-host-mapping)
               (lambda (_host) 'local))
              ((symbol-function 'omnigent--create-resolve)
               (lambda (draft &rest _)
                 (let ((fields (cdr draft)))
                   (should
                    (equal (alist-get 'host_type fields) "external"))
                   (should (equal (alist-get 'host_id fields) "host"))
                   (should
                    (equal
                     (alist-get 'workspace fields)
                     (expand-file-name (or root default-directory))))
                   (should
                    (equal
                     (alist-get 'worktree_selection fields)
                     (list (alist-get 'workspace fields))))
                   (should-not (assq 'project_id fields))
                   (should-not (alist-get 'git fields))))))
      (with-temp-buffer
        (setq default-directory "~/repo/subdir/")
        (omnigent-sessions-create-from-file)
        (setq
         buffer-file-name "/repo/subdir/file"
         root "~/repo/")
        (omnigent-sessions-create-from-file)
        (setq root nil)
        (omnigent-sessions-create-from-file)))))

(ert-deftest omnigent-sessions-create-from-file-prefix-opens-menu ()
  "Open the creation menu with the file workspace when given a prefix."
  (let ((omnigent-session-default-host nil)
        (omnigent-session-default-workspace "/configured")
        omnigent--create-draft
        menu)
    (cl-letf (((symbol-function 'project-current)
               (lambda (&rest _) (cons 'transient "/repo/")))
              ((symbol-function 'omnigent-sessions--read-workspace)
               (lambda (callback _session _host workspace _mapping)
                 (funcall callback (cons "host" workspace))))
              ((symbol-function 'omnigent-workspace-host-mapping)
               (lambda (_host) 'local))
              ((symbol-function 'omnigent--create-check-routing)
               (lambda (callback)
                 (setf (alist-get
                        'routing (cdr omnigent--create-draft))
                       nil)
                 (funcall callback)))
              ((symbol-function 'omnigent--create-resolve)
               (lambda (&rest _)
                 (ert-fail "Submitted without the menu")))
              ((symbol-function 'omnigent--create-menu)
               (lambda () (setq menu omnigent--create-draft))))
      (with-temp-buffer
        (setq buffer-file-name "/repo/subdir/file")
        (omnigent-sessions-create-from-file '(4))
        (should menu)
        (should (equal (alist-get 'host_id (cdr menu)) "host"))
        (should (equal (alist-get 'workspace (cdr menu)) "/repo/"))
        (should
         (equal
          (alist-get 'worktree_selection (cdr menu)) '("/repo/")))))))

(ert-deftest omnigent-sessions-create-from-remote-file-reuses-prefix
    ()
  "Find the project under the file's TRAMP prefix and submit its native path."
  (with-temp-buffer
    (setq buffer-file-name "/ssh:dev@runner:/repo/subdir/file")
    (let ((omnigent-session-default-host nil)
          (omnigent-host-address-function (lambda (_) "dev@runner"))
          (project-root-path "/ssh:dev@runner:/repo/")
          submitted)
      (cl-letf (((symbol-function 'project-current)
                 (lambda (&rest _)
                   (should
                    (equal
                     default-directory
                     "/ssh:dev@runner:/repo/subdir/"))
                   (and project-root-path
                        (cons 'transient project-root-path))))
                ((symbol-function 'omnigent-sessions--read-workspace)
                 (lambda (callback _session _host workspace _mapping)
                   (funcall callback (cons "runner-id" workspace))))
                ((symbol-function 'omnigent--create-resolve)
                 (lambda (draft &rest _)
                   (setq submitted
                         (alist-get 'workspace (cdr draft))))))
        (omnigent-sessions-create-from-file)
        (should (equal submitted "/repo/"))
        (setq
         project-root-path nil
         default-directory "/ssh:dev@runner:/repo/subdir/"
         buffer-file-name nil)
        (omnigent-sessions-create-from-file)
        (should (equal submitted "/repo/subdir/"))
        (let ((omnigent-host-address-function
               (lambda (_) "other-runner")))
          (setq submitted nil)
          (should-error
           (omnigent-sessions-create-from-file)
           :type 'user-error)
          (should-not submitted))))))

(ert-deftest omnigent-sessions-create-prefix-uses-same-defaults ()
  "Use the same draft for quick creation and the menu."
  (let ((omnigent-session-default-agent "configured")
        quick
        menu)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &rest _)
                 (should (equal method "GET"))
                 (should (equal path "/v1/info"))
                 (funcall callback 200 nil)))
              ((symbol-function 'omnigent--create-default-worktree)
               (lambda (_draft callback &optional _cancel)
                 (funcall callback)))
              ((symbol-function 'omnigent--create-resolve)
               (lambda (draft &optional session menu)
                 (should-not session)
                 (should menu)
                 (setq quick draft)))
              ((symbol-function 'omnigent--create-menu)
               (lambda () (setq menu omnigent--create-draft))))
      (with-temp-buffer
        (setq
         major-mode 'omnigent-conversation-mode
         omnigent-conversation-host-id "host-a"
         omnigent-conversation-header-data '((workspace . "/repo")))
        (omnigent-sessions-create)
        (omnigent-sessions-create '(4))
        (should (eq (alist-get 'routing (cdr quick)) 'pending))
        (should-not (alist-get 'routing (cdr menu)))
        (should
         (equal
          (assq-delete-all 'routing (copy-alist (cdr quick)))
          (assq-delete-all 'routing (copy-alist (cdr menu)))))
        (should (equal (alist-get 'host_id (cdr menu)) "host-a"))
        (should (equal (alist-get 'workspace (cdr menu)) "/repo"))
        (should
         (equal
          (alist-get 'agent_reference (cdr menu)) "configured"))))))

(ert-deftest omnigent-sessions-create-applies-selected-agent-overrides
    ()
  "Send agent overrides on quick creation and after agent selection."
  (let ((omnigent-session-default-host "host")
        (omnigent-session-default-workspace nil)
        (omnigent-session-default-agent "a")
        (omnigent-session-agent-overrides
         '(("Codex" .
            ((model_override . "override")
             (reasoning_effort . "high")
             (title . "Agent title")
             (terminal_launch_args . ["--flag" "value"])
             (git (branch_name . "feature") (base_branch . "main"))
             (agent_id . "wrong")))))
        omnigent--create-draft
        payload)
    (cl-letf (((symbol-function 'omnigent--create-menu) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should (assoc "Codex [b]" choices))
                 "Codex [b]"))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (cond
                  ((equal path "/v1/info")
                   (funcall callback 200 nil))
                  ((member
                    path
                    '("/v1/hosts/host/worktrees?path=%2Frepo"
                      "/v1/hosts/host/worktrees?path=%2Fmain"))
                   (funcall callback
                            200
                            '((data
                               .
                               [((path . "/main") (is_main . t))
                                ((path . "/repo"))]))))
                  ((equal path "/v1/agents")
                   (funcall callback
                            200
                            '((data
                               .
                               [((id . "a") (name . "Codex"))
                                ((id . "b") (name . "Codex"))]))))
                  (t
                   (should (equal method "POST"))
                   (should (equal path "/v1/sessions"))
                   (setq payload data))))))
      (with-temp-buffer
        (setq major-mode 'omnigent-conversation-mode)
        (let ((omnigent-conversation-host-id "host")
              (omnigent-conversation-header-data
               '((workspace . "/repo"))))
          (omnigent-sessions-create)))
      (should (equal (cdr (assoc "workspace" payload)) "/main"))
      (setq omnigent-session-default-workspace "/main")
      (should (equal (cdr (assoc "agent_id" payload)) "a"))
      (should (equal (cdr (assoc "reasoning_effort" payload)) "high"))
      (should
       (equal (cdr (assoc "model_override" payload)) "override"))
      (should
       (equal
        (cdr (assoc "terminal_launch_args" payload))
        ["--flag" "value"]))
      (should
       (equal
        (cdr (assoc "git" payload))
        '((branch_name . "feature") (base_branch . "main"))))
      (omnigent-sessions-create '(4))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) "")))
        (omnigent--create-title))
      (omnigent--create-submit)
      (should-not (assoc "title" payload))
      (omnigent-sessions-create '(4))
      (omnigent--create-agent)
      (should
       (equal
        (alist-get
         'model_override (cdr omnigent--create-draft))
        "override"))
      (omnigent--create-submit)
      (should (equal (cdr (assoc "agent_id" payload)) "b"))
      (should
       (equal (cdr (assoc "model_override" payload)) "override"))
      (should (equal (cdr (assoc "reasoning_effort" payload)) "high"))
      (should (equal (cdr (assoc "title" payload)) "Agent title")))))

(ert-deftest omnigent-sessions-create-managed-uses-configured-defaults
    ()
  "Create a managed session without prompting for a connected host."
  (let ((omnigent-session-default-host-type "managed")
        (omnigent-session-default-agent "agent")
        (omnigent-session-agent-overrides
         '(("Agent" . ((model_override . "model")))))
        (omnigent-session-default-sandbox nil)
        supports-host-id
        request)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional payload)
                 (cond
                  ((equal path "/v1/agents")
                   (funcall callback
                            200
                            '((data
                               .
                               [((id . "agent") (name . "Agent"))]))))
                  ((equal path "/v1/info")
                   (funcall callback
                            200
                            `((sandbox_provider . "provider")
                              (request_managed_sandbox_host_id
                               . ,supports-host-id))))
                  ((equal
                    path "/v1/sandbox-profiles?provider=provider")
                   (funcall callback 200 '((managed_providers . []))))
                  (t
                   (setq request (list method path payload)))))))
      (omnigent-sessions-create)
      (should (equal (car request) "POST"))
      (should (equal (cadr request) "/v1/sessions"))
      (should
       (equal (cdr (assoc "host_type" (caddr request))) "managed"))
      (should
       (equal (cdr (assoc "model_override" (caddr request))) "model"))
      (should-not (assoc "sandbox_provider" (caddr request)))
      (should-not (assoc "host_id" (caddr request)))
      (setq supports-host-id t)
      (let ((omnigent-session-default-sandbox
             '((sandbox_provider . "custom")
               (sandbox_profile_id . "profile")
               (sandbox_profile_revision . "rev")
               (workspaces "https://example.com/repo.git#main"))))
        (omnigent-sessions-create)
        (let ((payload (caddr request)))
          (should
           (string-match-p
            (rx
             string-start
             (= 12 hex-digit)
             "4"
             (= 3 hex-digit)
             (any "89ab")
             (= 15 hex-digit)
             string-end)
            (cdr (assoc "host_id" payload))))
          (should
           (equal (cdr (assoc "sandbox_provider" payload)) "custom"))
          (should
           (equal
            (cdr (assoc "sandbox_profile_id" payload)) "profile"))
          (should
           (equal
            (cdr (assoc "sandbox_profile_revision" payload)) "rev"))
          (should
           (equal
            (cdr (assoc "workspaces" payload))
            ["https://example.com/repo.git#main"])))))))

(ert-deftest omnigent-sessions-create-picks-required-sandbox-profile
    ()
  "Use completion for a required profile and send its exact revision."
  (let ((omnigent-session-default-host-type "managed")
        (omnigent-session-default-agent "Agent")
        payload)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method path callback &optional data)
                 (cond
                  ((equal path "/v1/agents")
                   (funcall callback
                            200
                            '((data
                               .
                               [((id . "agent") (name . "Agent"))]))))
                  ((equal path "/v1/info")
                   (funcall callback
                            200
                            '((sandbox_provider . "provider"))))
                  ((equal
                    path "/v1/sandbox-profiles?provider=provider")
                   (funcall callback
                            200
                            '((managed_providers . ["provider"])
                              (profiles
                               .
                               [((name . "Profile")
                                 (id . "profile")
                                 (revision . "revision"))]))))
                  ((equal path "/v1/sessions")
                   (setq payload data))
                  (t
                   (ert-fail path)))))
              ((symbol-function 'completing-read)
               (lambda (prompt choices &rest _)
                 (should (equal prompt "Sandbox profile: "))
                 (caar choices))))
      (omnigent-sessions-create)
      (should
       (equal (cdr (assoc "sandbox_profile_id" payload)) "profile"))
      (should
       (equal
        (cdr (assoc "sandbox_profile_revision" payload)) "revision"))
      (should-not (assoc "sandbox_provider" payload)))))

(ert-deftest omnigent-sessions-create-canceled-location-restores-menu
    ()
  "Cancel host or workspace selection without changing the menu draft."
  (dolist (hosts
           '([((host_id . "one") (status . "online"))]
             [((host_id . "one") (status . "online"))
              ((host_id . "two") (status . "online"))]))
    (let* ((draft
            (list omnigent-transport--generation '(title . "Draft")))
           (omnigent--create-draft draft)
           restored)
      (cl-letf (((symbol-function 'omnigent-transport-request)
                 (lambda (method path callback &optional _data)
                   (should (equal method "GET"))
                   (should (equal path "/v1/hosts"))
                   (funcall callback 200 (list (cons 'hosts hosts)))))
                ((symbol-function
                  'omnigent-sessions--workspace-directories)
                 (lambda (_host _path callback &rest _args)
                   (funcall callback 200 nil)))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) (signal 'quit nil)))
                ((symbol-function 'omnigent--create-menu)
                 (lambda () (setq restored omnigent--create-draft))))
        (omnigent--create-submit)
        (should (eq restored draft))
        (should (equal (cdr draft) '((title . "Draft"))))))))

(ert-deftest omnigent-sessions-refreshes-after-reconnect ()
  (let (opened
        (count 0)
        (omnigent-sessions-updates nil))
    (cl-letf (((symbol-function
                'omnigent-transport-start-session-updates)
               (lambda (_frame _error open)
                 (setq opened open)
                 'handle))
              ((symbol-function 'omnigent-session-refresh)
               (lambda () (cl-incf count))))
      (omnigent-sessions-start)
      (funcall opened)
      (funcall opened)
      (should (= count 3)))))

(ert-deftest omnigent-sessions-refresh-queues-one-follow-up ()
  "Run one full follow-up refresh after success, failure, or invalidation."
  (dolist (result '(success failure invalidated))
    (let ((omnigent-sessions nil)
          (omnigent-sessions-truncated nil)
          (omnigent-sessions--refresh-number 0)
          (omnigent-sessions--refresh-state nil)
          (omnigent-sessions--buffers
           (list (cons "open" (current-buffer))))
          (omnigent-sessions-change-hook nil)
          (omnigent-sessions-error-hook (list #'ignore))
          callbacks
          children
          resources)
      (cl-letf (((symbol-function 'omnigent-sessions-refresh-projects)
                 #'ignore)
                ((symbol-function 'omnigent-transport-list-sessions)
                 (lambda (callback) (push callback callbacks)))
                ((symbol-function 'omnigent-sessions-refresh-children)
                 (lambda (id) (push id children)))
                ((symbol-function
                  'omnigent-session--refresh-resources)
                 (lambda (force) (push force resources))))
        (omnigent-session-refresh)
        (omnigent-session-refresh)
        (omnigent-session-refresh)
        (should (= (length callbacks) 1))
        (should (equal children '("open")))
        (should (equal resources '(t)))
        (when (eq result 'invalidated)
          ;; A confirmed session mutation invalidates the response.
          (cl-incf omnigent-sessions--refresh-number))
        (funcall (car callbacks)
                 (if (eq result 'failure)
                     500
                   200)
                 '((data . [((id . "first"))])))
        (should
         (equal
          omnigent-sessions
          (when (eq result 'success)
            '(((id . "first"))))))
        (should (= (length callbacks) 2))
        (should (equal children '("open" "open")))
        (should (equal resources '(t t)))
        (funcall (car callbacks) 200 '((data . [((id . "second"))])))
        (should (equal omnigent-sessions '(((id . "second")))))
        (should (= (length callbacks) 2))
        (should-not omnigent-sessions--refresh-state)))))

(ert-deftest omnigent-sessions-refresh-preserves-live-root-updates ()
  "Apply unaffected REST rows and retain live changes and removals."
  (let ((omnigent-sessions
         '(((id . "changed")
            (status . "running")
            (updated_at . "2026-12-02T00:00:00Z"))
           ((id . "removed"))))
        (omnigent-sessions--refresh-number 0)
        (omnigent-sessions--refresh-state nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        callbacks)
    (cl-letf (((symbol-function 'omnigent-transport-list-sessions)
               (lambda (handler &rest _args)
                 (push handler callbacks)))
              ((symbol-function 'omnigent-sessions--watch) #'ignore)
              ((symbol-function 'omnigent-sessions-refresh-projects)
               #'ignore)
              ((symbol-function
                'omnigent-sessions--check-project-more)
               #'ignore))
      (omnigent-session-refresh)
      (omnigent-sessions--frame
       '((type . "changed")
         (items
          .
          [((id . "changed")
            (status . "idle")
            (updated_at . "2026-12-02T00:00:00Z"))])))
      (omnigent-sessions--frame
       '((type . "removed") (ids . ["removed"])))
      (funcall (car callbacks)
               200
               '((data
                  .
                  [((id . "changed")
                    (status . "running")
                    (updated_at . "2026-12-02T00:00:00Z"))
                   ((id . "removed")) ((id . "new"))])))
      (should (= (length callbacks) 1))
      (should
       (equal
        omnigent-sessions
        '(((id . "changed")
           (status . "idle")
           (updated_at . "2026-12-02T00:00:00Z"))
          ((id . "new"))))))))

(ert-deftest omnigent-sessions-create-reports-agent-list-failure ()
  "Do not prompt or create a session if agent lookup fails."
  (dolist
      (case
       '((nil 500 nil "List agents: 500")
         (nil 200 ((data . [])) "Create session: No agents available")
         ("Agent"
          200
          ((data . []))
          "Create session: client error (No agent matches the configured default \"Agent\".)")
         ("Agent" 200
          ((data
            .
            [((id . "a") (name . "Agent"))
             ((id . "b") (name . "Agent"))]))
          "Create session: client error (Multiple agents named \"Agent\". Set the default to an agent ID.)")))
    (pcase-let ((`(,reference ,status ,body ,expected-error) case))
      (let ((omnigent-session-default-agent reference)
            errors
            requests
            menu
            (omnigent-sessions-error-hook nil))
        (setq omnigent-sessions-error-hook
              (list (lambda (error) (push error errors))))
        (cl-letf (((symbol-function
                    'omnigent-sessions--read-workspace)
                   (lambda (callback)
                     (funcall callback '("host-b" . "/srv/project"))))
                  ((symbol-function 'omnigent-transport--request)
                   (lambda (_session-id
                            method path callback &optional _data)
                     (push (list method path) requests)
                     (funcall callback status body)))
                  ((symbol-function 'completing-read)
                   (lambda (&rest _)
                     (ert-fail "Unexpected agent prompt")))
                  ((symbol-function 'omnigent--create-menu)
                   (lambda () (setq menu t)))
                  ((symbol-function 'read-string)
                   (lambda (&rest _)
                     (ert-fail "Unexpected title prompt")))
                  ((symbol-function 'omnigent-session-refresh)
                   (lambda () (ert-fail "Unexpected refresh"))))
          (omnigent-sessions-create)
          (should (equal requests '(("GET" "/v1/agents"))))
          (should (equal errors (list expected-error)))
          (should (eq menu (and reference t))))))))

(ert-deftest
    omnigent-sessions-create-includes-title-and-handles-result
    ()
  "Send the selected agent and title; apply the confirmed row on success."
  (dolist (status '(201 500))
    (let ((omnigent-sessions nil)
          (omnigent-session-agent-overrides
           '(("Agent" . ((title . "My session")))))
          (omnigent-sessions-open-hook nil)
          (omnigent-sessions-error-hook nil)
          (refreshes 0)
          errors
          opened
          callback
          payload
          requests
          (session '((id . "new") (title . "My session"))))
      (setq
       omnigent-sessions-open-hook (list (lambda (value) (push value opened)))
       omnigent-sessions-error-hook (list (lambda (error) (push error errors))))
      (cl-letf
          (((symbol-function 'omnigent-sessions--read-workspace)
            (lambda (callback)
              (funcall callback '("host-b" . "/srv/project"))))
           ((symbol-function 'omnigent--create-menu) #'ignore)
           ((symbol-function 'omnigent-transport--request)
            (lambda (_session-id method path cb &optional data)
              (push (list method path) requests)
              (cond
               ((equal
                 path
                 "/v1/hosts/host-b/worktrees?path=%2Fsrv%2Fproject")
                (funcall cb 400 nil))
               ((equal path "/v1/agents")
                (funcall cb
                         200
                         '((data
                            .
                            [((id . "agent-a") (name . "Agent"))
                             ((id . "agent-b") (name . "Agent"))]))))
               (t
                (setq
                 callback cb
                 payload data)))))
           ((symbol-function 'completing-read)
            (lambda (&rest _) "Agent [agent-b]"))
           ((symbol-function 'read-string)
            (lambda (&rest _) "My session"))
           ((symbol-function 'omnigent-session-refresh)
            (lambda () (cl-incf refreshes))))
        (omnigent-sessions-create)
        (should
         (equal
          (reverse requests)
          '(("GET" "/v1/agents")
            ("GET" "/v1/hosts/host-b/worktrees?path=%2Fsrv%2Fproject")
            ("POST" "/v1/sessions"))))
        (should (equal (cdr (assoc "title" payload)) "My session"))
        (should (equal (cdr (assoc "agent_id" payload)) "agent-b"))
        (should (equal (cdr (assoc "host_id" payload)) "host-b"))
        (should
         (equal (cdr (assoc "workspace" payload)) "/srv/project"))
        (should (= refreshes 0))
        (should-not opened)
        (should-not errors)
        (funcall callback
                 status
                 (if (= status 201)
                     session
                   '((detail . "Create denied"))))
        (should (= refreshes 0))
        (if (= status 201)
            (progn
              (should (equal opened (list session)))
              (should
               (equal
                (alist-get
                 'title (omnigent-sessions-row "new"))
                "My session"))
              (should-not errors))
          (should-not opened)
          (should
           (equal
            errors '("Create session: 500 (Create denied)"))))))))

(ert-deftest
    omnigent-sessions-create-selects-host-and-workspace-separately
    ()
  "Change the host without opening a workspace prompt, then use that host."
  (let ((omnigent--create-draft
         (list
          omnigent-transport--generation
          (cons 'host_id "old")
          (cons 'workspace "/old")
          (list 'git (cons 'branch_name "feature"))))
        (menu-count 0))
    (cl-letf (((symbol-function 'omnigent--create-menu)
               (lambda () (cl-incf menu-count)))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback)
                 (should (equal method "GET"))
                 (pcase path
                   ("/v1/hosts/new/worktrees?path=%2Fnew"
                    (funcall callback 400 nil))
                   ("/v1/hosts"
                    (funcall callback
                             200
                             '((hosts
                                .
                                [((host_id . "new")
                                  (status . "online"))]))))
                   (_ (ert-fail path))))))
      (omnigent--create-host)
      (should
       (equal
        (alist-get 'host_id (cdr omnigent--create-draft)) "new"))
      (should-not (alist-get 'workspace (cdr omnigent--create-draft)))
      (should-not (alist-get 'git (cdr omnigent--create-draft)))
      (should (= menu-count 1))
      (cl-letf (((symbol-function 'omnigent-sessions--read-workspace)
                 (lambda (callback _session host workspace)
                   (should (equal host "new"))
                   (should-not workspace)
                   (funcall callback '("new" . "/new")))))
        (omnigent--create-workspace))
      (should
       (equal
        (alist-get 'workspace (cdr omnigent--create-draft)) "/new"))
      (should (= menu-count 2)))))

(ert-deftest omnigent-sessions-create-aborts-after-server-change ()
  "Do not send a selected host and workspace to a different server."
  (let ((omnigent-transport--generation 0)
        posted)
    (cl-letf (((symbol-function 'omnigent-sessions--read-workspace)
               (lambda (callback)
                 (funcall callback '("host-b" . "/srv/project"))))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        method _path callback &optional _data)
                 (if (equal method "GET")
                     (funcall callback
                              200
                              '((data
                                 .
                                 [((id . "agent")
                                   (name . "Agent"))])))
                   (setq posted t))))
              ((symbol-function 'completing-read)
               (lambda (&rest _)
                 (cl-incf omnigent-transport--generation)
                 "Agent")))
      (should-error (omnigent-sessions-create) :type 'user-error)
      (should-not posted))))

(ert-deftest omnigent-sessions-mutate-complete-subtree ()
  "Apply each operation to all descendants, including later pages."
  (dolist (operation '(archive unarchive delete))
    (let (writes
          result)
      (cl-letf (((symbol-function 'omnigent-transport-get-session)
                 (lambda (_id callback)
                   (funcall callback
                            200
                            `((archived
                               .
                               ,(if (eq operation 'unarchive)
                                    t
                                  :json-false))))))
                ((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (id callback &optional after)
                   (funcall callback
                            200
                            (cond
                             ((equal id "root")
                              (if after
                                  '((data
                                     .
                                     [((id . "sibling")
                                       (archived . t))]))
                                '((data . [((id . "child"))])
                                  (has_more . t)
                                  (last_id . "child"))))
                             ((equal id "child")
                              '((data . [((id . "grandchild"))])))
                             (t
                              '((data . [])))))))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id method path callback)
                   (should (equal method "GET"))
                   (should-not (eq operation 'delete))
                   (funcall
                    callback
                    200
                    (pcase path
                      ("/v1/sessions/root/side_chats"
                       '((data . [((id . "side"))])
                         (has_more . t)
                         (last_id . "side")))
                      ("/v1/sessions/root/side_chats?after=side"
                       '((data . [((id . "second"))])))
                      ("/v1/sessions/child/side_chats"
                       '((data . [((id . "nested"))])))
                      (_ '((data . [])))))))
                ((symbol-function
                  'omnigent-transport-set-session-archived)
                 (lambda (id archived callback)
                   (push (cons id archived) writes)
                   (funcall callback 204 nil)))
                ((symbol-function 'omnigent-transport-delete-session)
                 (lambda (id callback delete-branch)
                   (should delete-branch)
                   (push id writes)
                   (funcall callback 204 nil)))
                ((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (funcall (if (eq operation 'delete)
                     #'omnigent-sessions-delete
                   #'omnigent-sessions-toggle-archive)
                 "root" (lambda (status _body) (setq result status)))
        (should (equal result 204))
        (let ((ids
               (if (eq operation 'delete)
                   writes
                 (mapcar #'car writes))))
          (should
           (equal
            (sort (copy-sequence ids) #'string<)
            (if (eq operation 'delete)
                '("child" "grandchild" "root" "sibling")
              '("child"
                "grandchild"
                "nested"
                "root"
                "second"
                "sibling"
                "side"))))
          (unless (eq operation 'delete)
            (should (member "nested" (cdr (member "child" ids)))))
          (when (eq operation 'delete)
            (should (equal (car ids) "root"))
            (should
             (< (cl-position "child" ids :test #'equal)
                (cl-position "grandchild" ids :test #'equal)))))
        (unless (eq operation 'delete)
          (should
           (cl-every
            (lambda (write)
              (eq (cdr write) (eq operation 'archive)))
            writes)))))))

(ert-deftest omnigent-sessions-delete-stops-on-subtree-failure ()
  "Keep the parent when discovery or deletion of a child fails."
  (dolist (discovery-fails '(nil t))
    (let (writes
          result)
      (cl-letf (((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (id callback &optional _after)
                   (cond
                    ((equal id "root")
                     (funcall callback
                              200
                              '((data . [((id . "child"))]))))
                    (discovery-fails
                     (funcall callback 403 "Denied"))
                    (t
                     (funcall callback 200 '((data . [])))))))
                ((symbol-function 'omnigent-transport-delete-session)
                 (lambda (id callback delete-branch)
                   (should delete-branch)
                   (push id writes)
                   (funcall callback 403 "Denied")))
                ((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (omnigent-sessions-delete
         "root"
         (lambda (status body) (setq result (list status body))))
        (should (equal result '(403 "Denied")))
        (should
         (equal
          writes
          (unless discovery-fails
            '("child"))))))))

(ert-deftest
    omnigent-sessions-toggle-archive-and-delete-forward-results
    ()
  "Forward successful and failed results without refreshing the root list."
  (dolist (operation '(archive delete))
    (dolist (status '(200 202 204 500 (:error (connection-failed))))
      (let ((refreshes 0)
            request
            callback
            received
            (body '((result . "server result"))))
        (cl-letf (((symbol-function
                    'omnigent-transport-list-child-sessions)
                   (lambda (_id callback &optional _after)
                     (funcall callback 200 '((data . [])))))
                  ((symbol-function 'omnigent-transport--request)
                   (lambda (_session-id method path cb &optional data)
                     (if (equal method "GET")
                         (funcall cb
                                  200
                                  (if (string-suffix-p
                                       "/side_chats" path)
                                      '((data . []))
                                    '((archived . :json-false))))
                       (setq
                        request (list method path data)
                        callback cb))))
                  ((symbol-function 'omnigent-session-refresh)
                   (lambda () (cl-incf refreshes))))
          (let ((on-result
                 (lambda (result-status result-body)
                   (should (= refreshes 0))
                   (setq received (list result-status result-body)))))
            (if (eq operation 'archive)
                (omnigent-sessions-toggle-archive "session" on-result)
              (omnigent-sessions-delete "session" on-result)))
          (should
           (equal
            request
            (if (eq operation 'archive)
                '("PATCH" "/v1/sessions/session" (("archived" . t)))
              '("DELETE"
                "/v1/sessions/session?delete_branch=true"
                nil))))
          (should (= refreshes 0))
          (should-not received)
          (funcall callback status body)
          (should (= refreshes 0))
          (should (equal (car received) status))
          (should (eq (cadr received) body)))))))

(ert-deftest omnigent-sessions-delete-closes-conversation-on-success
    ()
  "Close the session's conversation buffer after a successful delete."
  (let ((omnigent-sessions--buffers nil)
        (callback nil)
        (buffer (generate-new-buffer " *delete-session*")))
    (unwind-protect
        (progn
          (omnigent-sessions-register-buffer "session" buffer)
          (save-window-excursion
            (let ((window (split-window-right)))
              (set-window-buffer window buffer)
              (cl-letf (((symbol-function
                          'omnigent-transport-list-child-sessions)
                         (lambda (_id callback &optional _after)
                           (funcall callback 200 '((data . [])))))
                        ((symbol-function
                          'omnigent-transport-delete-session)
                         (lambda (_id cb _delete-branch)
                           (setq callback cb)))
                        ((symbol-function 'omnigent-session-refresh)
                         #'ignore))
                (omnigent-sessions-delete "session" #'ignore)
                (should (buffer-live-p buffer))
                (funcall callback 204 nil)
                (should-not (buffer-live-p buffer))
                (should-not (window-live-p window))))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest omnigent-sessions-archive-closes-conversation-on-success
    ()
  "Close the conversation buffer when a session is archived."
  (let ((omnigent-sessions--buffers nil)
        (archive-callback nil)
        (buffer (generate-new-buffer " *archive-session*")))
    (unwind-protect
        (progn
          (omnigent-sessions-register-buffer "session" buffer)
          (save-window-excursion
            (let ((window (split-window-right)))
              (set-window-buffer window buffer)
              (cl-letf (((symbol-function
                          'omnigent-transport-list-child-sessions)
                         (lambda (_id callback &optional _after)
                           (funcall callback 200 '((data . [])))))
                        ((symbol-function
                          'omnigent-transport--request)
                         (lambda (_id _method _path callback)
                           (funcall callback 200 '((data . [])))))
                        ((symbol-function
                          'omnigent-transport-get-session)
                         (lambda (_id callback)
                           (funcall callback
                                    200
                                    '((archived . :json-false)))))
                        ((symbol-function
                          'omnigent-transport-set-session-archived)
                         (lambda (_id _archived callback)
                           (setq archive-callback callback)))
                        ((symbol-function 'omnigent-session-refresh)
                         #'ignore))
                (omnigent-sessions-toggle-archive "session" #'ignore)
                (should (buffer-live-p buffer))
                (funcall archive-callback 204 nil)
                (should-not (buffer-live-p buffer))
                (should-not (window-live-p window))))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest omnigent-sessions-toggle-archive-uses-server-state ()
  "Toggle both archive states and reject failed or malformed session reads."
  (dolist (state '(t :json-false))
    (let (payload
          result)
      (cl-letf (((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (_id callback &optional _after)
                   (funcall callback 200 '((data . [])))))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id
                          method path callback &optional data)
                   (if (equal method "GET")
                       (funcall callback
                                200
                                (if (string-suffix-p
                                     "/side_chats" path)
                                    '((data . []))
                                  `((archived . ,state))))
                     (setq payload (json-encode data))
                     (funcall callback 200 data))))
                ((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (omnigent-sessions-toggle-archive
         "session" (lambda (status _body) (setq result status)))
        (should (= result 200))
        (should
         (equal
          payload
          (if (eq state t)
              "{\"archived\":false}"
            "{\"archived\":true}"))))))
  (dolist (response
           '((403 . ((detail . "Denied")))
             (200 . ((id . "session")))))
    (let (result)
      (cl-letf (((symbol-function 'omnigent-transport-get-session)
                 (lambda (_id callback)
                   (funcall callback (car response) (cdr response))))
                ((symbol-function
                  'omnigent-transport-set-session-archived)
                 (lambda (&rest _)
                   (ert-fail "Unexpected archive update"))))
        (omnigent-sessions-toggle-archive
         "session"
         (lambda (status body) (setq result (list status body))))
        (should
         (equal
          result
          (if (= (car response) 403)
              (list 403 (cdr response))
            '(nil "Invalid session archive state"))))))))

(ert-deftest omnigent-sessions-workspace-completes-host-directories ()
  "Complete directories through the server, including pagination and nested paths."
  (let ((omnigent-server-url "https://server-a.example")
        requests
        result)
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (push path requests)
            (funcall
             callback
             200
             (cond
              ((equal path "/v1/hosts")
               '((hosts
                  .
                  [((host_id . "host-b")
                    (name . "Devbox")
                    (status . "online"))])))
              ((equal path "/v1/hosts/host-b/filesystem?limit=1000")
               '((data
                  .
                  [((name . "projects")
                    (path . "/home/remote/projects")
                    (type . "directory"))
                   ((name . "readme")
                    (path . "/home/remote/readme")
                    (type . "file"))])
                 (has_more . t)))
              ((string-match-p
                "&after=%2Fhome%2Fremote%2Freadme\\'" path)
               '((data
                  .
                  [((name . "z #")
                    (path . "/home/remote/z #")
                    (type . "directory"))])))
              ((equal
                path
                "/v1/hosts/host-b/filesystem/~/projects/?limit=1000")
               '((data
                  .
                  [((name . "src")
                    (path
                     . "/home/remote/projects/src")
                    (type . "directory"))])))
              ((equal path "/v1/hosts/host-b/filesystem/?limit=1000")
               '((data
                  .
                  [((name . "srv")
                    (path . "/srv")
                    (type . "directory"))])))
              ((equal
                path
                "/v1/hosts/host-b/filesystem/srv/project%20%231?limit=1000")
               '((data . []) (has_more . :json-false)))
              (t
               (ert-fail
                (format "Unexpected filesystem query: %s" path)))))))
         ((symbol-function 'file-directory-p)
          (lambda (&rest _)
            (ert-fail "Must not inspect Emacs's filesystem")))
         ((symbol-function 'completing-read)
          (lambda (prompt table &rest options)
            (should (string-match-p "Workspace on Devbox:" prompt))
            (should-not (nth 2 options)) ; No initial directory.
            (should-not (nth 4 options)) ; No default selection.
            (should
             (eq
              (completion-metadata-get
               (completion-metadata "" table nil) 'category)
              'omnigent-workspace))
            (should (= (length requests) 3)) ; Initial home listing is already cached.
            (should
             (equal
              (all-completions "" table) '("~/" "projects/" "z #/")))
            (let ((count (length requests)))
              (should
               (equal (try-completion "pro" table) "projects/"))
              (should (= (length requests) count)))
            (should
             (equal (all-completions "projects/" table) '("" "src/")))
            (should (equal (all-completions "/" table) '("" "srv/")))
            "/srv/project #1")))
      (omnigent-sessions--read-workspace
       (lambda (target) (setq result target)))
      (should (equal result '("host-b" . "/srv/project #1")))
      (should (= (length requests) 6)))))

(ert-deftest
    omnigent-sessions-workspace-prompts-when-host-is-ambiguous
    ()
  "Use host IDs to distinguish equal names and exclude offline hosts."
  (let (prompts
        requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        _method path callback &optional _data)
                 (push path requests)
                 (funcall callback
                          200
                          (if (equal path "/v1/hosts")
                              '((hosts
                                 .
                                 [((host_id . "one")
                                   (name . "Box")
                                   (status . "online"))
                                  ((host_id . "two")
                                   (name . "Box")
                                   (status . "online"))
                                  ((host_id . "three")
                                   (name . "Build server")
                                   (status . "online"))
                                  ((host_id . "off")
                                   (name . "Box")
                                   (status . "offline"))]))
                            (if (string-suffix-p
                                 "/~/repo?limit=1000" path)
                                '((data
                                   .
                                   [((name . "README")
                                     (path
                                      . "/home/runner/repo/README")
                                     (type . "file"))]))
                              '((data . [])))))))
              ((symbol-function 'completing-read)
               (lambda (prompt choices &rest _)
                 (push prompt prompts)
                 (if (equal prompt "Execution host: ")
                     (progn
                       (should
                        (equal
                         choices
                         '(("Box [one]" . "one")
                           ("Box [two]" . "two")
                           ("Build server" . "three"))))
                       "Box [two]")
                   "repo"))))
      (omnigent-sessions--read-workspace
       (lambda (target) (setq result target)))
      (should (equal result (cons "two" "/home/runner/repo")))
      (should (= (length prompts) 2))
      (should
       (equal
        (car requests)
        "/v1/hosts/two/filesystem/~/repo?limit=1000")))))

(ert-deftest omnigent-sessions-workspace-requires-an-online-host ()
  "Report failed discovery or no online hosts without prompting."
  (dolist (response
           '((500 . ((detail . "Discovery failed")))
             (200 . ((hosts . [])))
             (200 .
                  ((hosts
                    . [((host_id . "off") (status . "offline"))])))))
    (let (errors
          (omnigent-sessions-error-hook nil))
      (setq omnigent-sessions-error-hook
            (list (lambda (error) (push error errors))))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id
                          _method path callback &optional _data)
                   (should (equal path "/v1/hosts"))
                   (funcall callback (car response) (cdr response))))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) (ert-fail "Unexpected prompt"))))
        (omnigent-sessions--read-workspace
         (lambda (_) (ert-fail "Unexpected selection")))
        (should (= (length errors) 1))))))

(ert-deftest omnigent-sessions-workspace-validates-input-on-the-host
    ()
  "Reject empty/TRAMP input and validate typed directories through the server."
  (dolist (input '("" "/ssh:devbox:/repo/" "bad\0path"))
    (should-error
     (omnigent-sessions--native-workspace input)
     :type 'user-error))
  (dolist (path
           '("/srv/repo"
             "~/repo"
             "C:/Users/agent/repo"
             "\\\\server\\share\\repo"))
    (should (equal (omnigent-sessions--native-workspace path) path)))
  (dolist (status '(403 404 409 504 (:error (connection-failed))))
    (let (errors
          (omnigent-sessions-error-hook nil))
      (setq omnigent-sessions-error-hook
            (list (lambda (error) (push error errors))))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id
                          _method path callback &optional _data)
                   (cond
                    ((equal path "/v1/hosts")
                     (funcall callback
                              200
                              '((hosts
                                 .
                                 [((host_id . "host")
                                   (status . "online"))]))))
                    ((equal
                      path "/v1/hosts/host/filesystem?limit=1000")
                     (funcall callback 200 '((data . []))))
                    (t
                     (funcall callback
                              status
                              '((detail
                                 . "Directory unavailable")))))))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "/remote/path")))
        (omnigent-sessions--read-workspace
         (lambda (_) (ert-fail "Unexpected selection")))
        (should (= (length errors) 1))))))

(ert-deftest omnigent-sessions-create-waits-for-async-choices ()
  "Return between requests and prompt only after each required response arrives."
  (let ((omnigent-sessions nil)
        (omnigent-sessions-open-hook nil)
        requests
        callback
        opened
        (prompts 0)
        (refreshes 0))
    (setq omnigent-sessions-open-hook
          (list (lambda (session) (setq opened session))))
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id method path cb &optional data)
                 (push (list method path data) requests)
                 (setq callback cb)))
              ((symbol-function 'accept-process-output)
               (lambda (&rest _)
                 (ert-fail
                  "A command must not wait for network output")))
              ((symbol-function 'completing-read)
               (lambda (prompt _choices &rest _)
                 (cl-incf prompts)
                 (if (string-prefix-p "Workspace on " prompt)
                     "repo"
                   "Agent")))
              ((symbol-function 'read-string)
               (lambda (&rest _) "Async selection"))
              ((symbol-function 'omnigent-session-refresh)
               (lambda () (cl-incf refreshes))))
      (omnigent-sessions-create)
      (should (equal (cadar requests) "/v1/hosts"))
      (should (= prompts 0))
      (funcall callback
               200
               '((hosts
                  . [((host_id . "host") (status . "online"))])))
      (should
       (equal
        (cadar requests) "/v1/hosts/host/filesystem?limit=1000"))
      (should (= prompts 0))
      (funcall callback 200 '((data . [])))
      (should (= prompts 1))
      (should
       (equal
        (cadar requests)
        "/v1/hosts/host/filesystem/~/repo?limit=1000"))
      (funcall callback
               200
               '((data
                  .
                  [((name . "README")
                    (path . "/home/runner/repo/README")
                    (type . "file"))])))
      (should (equal (cadar requests) "/v1/agents"))
      (should (= prompts 1))
      (funcall callback
               200
               '((data . [((id . "agent") (name . "Agent"))])))
      (should (= prompts 2))
      (should
       (equal
        (cadar requests)
        "/v1/hosts/host/worktrees?path=%2Fhome%2Frunner%2Frepo"))
      (funcall callback 400 nil)
      (should (equal (caar requests) "POST"))
      (should
       (equal
        (cdr (assoc "workspace" (caddar requests)))
        "/home/runner/repo"))
      (should-not opened)
      (should (= refreshes 0))
      (funcall callback 201 '((id . "new")))
      (should (equal opened '((id . "new"))))
      (should (omnigent-sessions-row "new"))
      (should (= refreshes 0)))))

(ert-deftest omnigent-sessions-workspace-completion-does-not-wait ()
  "Cache asynchronous directory results without duplicate requests or late UI updates."
  (let ((requests 0)
        (updates 0)
        directory-callback
        late-callback)
    (cl-letf (((symbol-function
                'omnigent-sessions--workspace-directories)
               (lambda (_host _path callback &rest _)
                 (cl-incf requests)
                 (setq directory-callback callback)))
              ((symbol-function 'omnigent-transport--request)
               #'ignore)
              ((symbol-function 'accept-process-output)
               (lambda (&rest _)
                 (ert-fail
                  "Completion must not wait for network output")))
              ((symbol-function 'active-minibuffer-window)
               (lambda () (selected-window)))
              ((symbol-function 'minibuffer-contents-no-properties)
               (lambda () "repo/"))
              ((symbol-function 'featurep)
               (let ((original (symbol-function 'featurep)))
                 (lambda (feature &optional subfeature)
                   (if (eq feature 'vertico)
                       t
                     (funcall original feature subfeature)))))
              ((symbol-function 'vertico--exhibit)
               (lambda (&rest _)
                 (should (eq (symbol-value 'vertico--input) t))
                 (cl-incf updates)))
              ((symbol-function 'redisplay) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (all-completions "other/partial" table)
                 (should (= requests 0))
                 (should
                  (equal
                   (completion-boundaries
                    "repo/" table nil "")
                   '(5 . 0)))
                 (should
                  (equal
                   (completion-boundaries
                    "repo/partial" table nil "")
                   '(5 . 0)))
                 (should (= requests 0))
                 (should
                  (equal (all-completions "repo/" table) '("")))
                 (should
                  (equal (all-completions "repo/" table) '("")))
                 (should (= requests 1))
                 (with-current-buffer (window-buffer
                                       (selected-window))
                   (set
                    (make-local-variable 'vertico--input)
                    '("repo/" . 5)))
                 (funcall directory-callback
                          200
                          '(((name . "src") (type . "directory"))))
                 (should (= updates 1))
                 (with-current-buffer (window-buffer
                                       (selected-window))
                   (kill-local-variable 'vertico--input))
                 (should
                  (equal
                   (all-completions "repo/" table) '("" "src/")))
                 (all-completions "other/" table)
                 (setq late-callback directory-callback)
                 "repo")))
      (omnigent-sessions--select-workspace
       omnigent-transport--generation
       "host"
       "Host"
       #'ignore
       nil
       200
       nil)
      (cl-letf (((symbol-function 'active-minibuffer-window)
                 (lambda ()
                   (ert-fail
                    "A closed prompt must ignore late results"))))
        (funcall late-callback 200 '(((name . "late"))))))))

(ert-deftest
    omnigent-sessions-workspace-resolves-empty-directory-via-parent
    ()
  "Resolve an empty workspace through the parent, including later pages."
  (let ((omnigent-host-address-function
         (lambda (_) (ert-fail "Unexpected host address lookup")))
        paths
        result)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method path callback)
                 (push path paths)
                 (funcall callback
                          200
                          (pcase (length paths)
                            (1 '((data . [])))
                            (2
                             '((has_more . t)
                               (data
                                .
                                [((name . "a")
                                  (type . "file")
                                  (path . "/home/runner/repo/a"))])))
                            (3
                             '((data
                                .
                                [((name . "empty")
                                  (type . "directory")
                                  (path
                                   . "/home/runner/repo/empty"))])))
                            (_
                             (ert-fail
                              "Unexpected listing request")))))))
      (omnigent-sessions--check-workspace
       "host" "~/repo/empty/" (lambda (target) (setq result target))))
    (should (equal result '("host" . "/home/runner/repo/empty")))
    (should
     (equal
      (nreverse paths)
      '("/v1/hosts/host/filesystem/~/repo/empty/?limit=1000"
        "/v1/hosts/host/filesystem/~/repo/?limit=1000"
        "/v1/hosts/host/filesystem/~/repo/?limit=1000&after=%2Fhome%2Frunner%2Frepo%2Fa")))))

(ert-deftest omnigent-sessions-workspace-reports-unresolved-home-path
    ()
  "Ask for an absolute path when the API cannot resolve an empty home."
  (let ((omnigent-host-address-function
         (lambda (_) (ert-fail "Unexpected host address lookup")))
        message)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method path callback)
                 (should
                  (equal
                   path "/v1/hosts/host/filesystem/~/?limit=1000"))
                 (funcall callback 200 '((data . [])))))
              ((symbol-function 'omnigent-sessions--error)
               (lambda (_operation _status details)
                 (setq message details))))
      (omnigent-sessions--check-workspace
       "host" "~/" (lambda (_) (ert-fail "Unexpected workspace"))))
    (should (equal message "Enter an absolute workspace path"))))

(ert-deftest omnigent-sessions-workspace-filesystem-url-encoding ()
  "Keep home distinct from root and encode path segments and cursors."
  (dolist
      (case
       '(("" "/v1/hosts/host%20id/filesystem?limit=1000")
         ("/" "/v1/hosts/host%20id/filesystem/?limit=1000")
         ("~/a #?"
          "/v1/hosts/host%20id/filesystem/~/a%20%23%3F?limit=1000")
         ("C:\\Users\\agent"
          "/v1/hosts/host%20id/filesystem/C%3A/Users/agent?limit=1000")))
    (should
     (equal
      (omnigent-sessions--filesystem-path
       "host id" (car case))
      (cadr case))))
  (should
   (string-suffix-p
    "&after=%2Fa%20%23"
    (omnigent-sessions--filesystem-path "host" "/" "/a #"))))

(ert-deftest
    omnigent-sessions-workspace-aborts-on-server-change-and-bad-pagination
    ()
  "Do not continue discovery on another server or loop on an invalid cursor."
  (let ((omnigent-transport--generation 0)
        selected)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id &rest _)
                 (cl-incf omnigent-transport--generation))))
      (omnigent-sessions--read-workspace
       (lambda (_) (setq selected t)))
      (should-not selected)))
  (let ((omnigent-transport--generation 0))
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        _method path callback &optional _data)
                 (funcall callback
                          200
                          (if (equal path "/v1/hosts")
                              '((hosts
                                 .
                                 [((host_id . "host")
                                   (status . "online"))]))
                            '((data . []))))))
              ((symbol-function 'completing-read)
               (lambda (&rest _)
                 (cl-incf omnigent-transport--generation)
                 "/repo")))
      (should-error
       (omnigent-sessions--read-workspace #'ignore)
       :type 'user-error)))
  (let (result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_session-id
                        _method _path callback &optional _data)
                 (funcall callback
                          200
                          '((data . []) (has_more . t))))))
      (omnigent-sessions--workspace-directories
       "host"
       "/"
       (lambda (status body) (setq result (list status body))))
      (should
       (equal result '(nil "Invalid filesystem pagination"))))))

(ert-deftest
    omnigent-sessions-mutation-results-survive-refresh-failure
    ()
  "Deliver the original mutation result even when the follow-up refresh signals."
  (dolist (operation
           '(omnigent-sessions-toggle-archive
             omnigent-sessions-delete))
    (let (callback
          received)
      (cl-letf (((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (_id callback &optional _after)
                   (funcall callback 200 '((data . [])))))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path callback)
                   (funcall callback 200 '((data . [])))))
                ((symbol-function
                  'omnigent-transport-set-session-archived)
                 (lambda (_id _archived cb) (setq callback cb)))
                ((symbol-function 'omnigent-transport-get-session)
                 (lambda (_id cb)
                   (funcall cb 200 '((archived . :json-false)))))
                ((symbol-function 'omnigent-transport-delete-session)
                 (lambda (_id cb _delete-branch) (setq callback cb)))
                ((symbol-function
                  'omnigent-sessions--refresh-affected-projects)
                 (lambda (_projects) (error "Refresh failed"))))
        (let ((on-result
               (lambda (status body)
                 (setq received (list status body)))))
          (funcall operation "id" on-result))
        (should
         (equal
          (should-error
           (funcall callback 202 '((queued . t))))
          '(error "Refresh failed")))
        (should (equal received '(202 ((queued . t))))))))
  (let ((omnigent-sessions nil)
        (omnigent-sessions-open-hook nil)
        opened)
    (setq omnigent-sessions-open-hook
          (list (lambda (session) (setq opened session))))
    (cl-letf (((symbol-function
                'omnigent-sessions--refresh-affected-projects)
               (lambda (_projects) (error "Refresh failed"))))
      (should
       (equal
        (should-error
         (omnigent-sessions--created 201 '((id . "new"))))
        '(error "Refresh failed")))
      (should (equal opened '((id . "new")))))))

(ert-deftest omnigent-sessions-create-grows-limit-before-refresh ()
  "Increase the root limit after valid creation, up to 1000."
  (let ((omnigent-sessions nil)
        (omnigent-transport-session-limit 998)
        (omnigent-sessions-open-hook (list #'ignore))
        (omnigent-sessions-error-hook nil)
        limits)
    (cl-letf (((symbol-function
                'omnigent-sessions--refresh-affected-projects)
               (lambda (_projects)
                 (push omnigent-transport-session-limit limits))))
      (omnigent-sessions--created 403 nil)
      (omnigent-sessions--created 201 nil)
      (dotimes (_ 3)
        (omnigent-sessions--created 201 '((id . "new"))))
      (should (equal (nreverse limits) '(999 1000 1000))))))

(ert-deftest omnigent-sessions-errors-retain-server-details ()
  "Retain server details when list, agent, and creation handlers report errors."
  (let ((omnigent-sessions--refresh-number 0)
        (omnigent-sessions-error-hook nil)
        errors)
    (setq omnigent-sessions-error-hook
          (list (lambda (error) (push error errors))))
    (cl-letf (((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent-transport-request)
               (lambda (_method _path callback)
                 (funcall callback
                          403
                          '((detail . "Access denied"))))))
      (omnigent-sessions--refreshed
       0 403 '((detail . "Access denied")))
      (omnigent-sessions--read-agent
       omnigent-transport--generation #'ignore)
      (omnigent-sessions--created 403 '((detail . "Access denied"))))
    (should
     (equal
      (nreverse errors)
      '("List sessions: 403 (Access denied)"
        "List agents: 403 (Access denied)"
        "Create session: 403 (Access denied)")))))

(ert-deftest omnigent-sessions-refresh-rejects-malformed-responses ()
  "Keep prior sessions and truncation state when a successful response is malformed."
  (dolist (body
           '(nil
             "not JSON"
             []
             ((unexpected . t))
             ((data . nil))
             ((data . "invalid"))
             ((data . [nil]))
             ((data . [((id . 7))]))))
    (let ((omnigent-sessions '(((id . "keep"))))
          (omnigent-sessions-truncated t)
          (omnigent-sessions--refresh-number 0)
          (omnigent-sessions--refresh-state nil)
          (omnigent-sessions-change-hook nil)
          (omnigent-sessions-error-hook nil)
          errors
          callback
          (changes 0))
      (setq
       omnigent-sessions-change-hook (list (lambda () (cl-incf changes)))
       omnigent-sessions-error-hook (list (lambda (error) (push error errors))))
      (cl-letf (((symbol-function 'omnigent-sessions-refresh-projects)
                 #'ignore)
                ((symbol-function 'omnigent-transport-list-sessions)
                 (lambda (cb) (setq callback cb))))
        (omnigent-session-refresh)
        (funcall callback 200 body)
        (should (equal omnigent-sessions '(((id . "keep")))))
        (should omnigent-sessions-truncated)
        (should (= changes 0))
        (should (= (length errors) 1))
        ;; An explicit empty array is a valid empty list, not a malformed response.
        (funcall callback 200 '((data . []) (has_more . :json-false)))
        (should-not omnigent-sessions)
        (should-not omnigent-sessions-truncated)
        (should (= changes 1))))))

(ert-deftest omnigent-sessions-selection-rejects-malformed-responses
    ()
  "Reject missing arrays and required row fields before prompting or continuing."
  (dolist (body
           '(nil
             "not JSON"
             []
             ((data . nil))
             ((data . [nil]))
             ((data . [((id . 7))]))
             ((hosts . [((host_id . "host"))]))))
    (let ((omnigent-sessions-error-hook nil)
          (omnigent-sessions-open-hook nil)
          errors
          result)
      (setq omnigent-sessions-error-hook
            (list (lambda (error) (push error errors))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _)
                   (ert-fail
                    "Malformed data must not reach a prompt")))
                ((symbol-function 'omnigent-session-refresh) #'ignore)
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_session-id
                          _method _path cb &optional _data)
                   (funcall cb 200 body))))
        (omnigent-sessions--select-host
         omnigent-transport--generation #'ignore nil 200 body)
        (omnigent-sessions--read-agent
         omnigent-transport--generation #'ignore)
        (omnigent-sessions--workspace-directories
         "host"
         "/repo"
         (lambda (status data) (setq result (list status data))))
        (omnigent-sessions--created 201 body)
        (should (= (length errors) 3))
        (should-not (car result))
        (should (stringp (cadr result)))))))

(ert-deftest omnigent-sessions-workspace-check-requires-a-listing ()
  "Do not accept a typed workspace when its successful check lacks a listing."
  (let ((omnigent-sessions-error-hook nil)
        errors
        selected)
    (setq omnigent-sessions-error-hook
          (list (lambda (error) (push error errors))))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "/repo"))
              ((symbol-function 'omnigent-transport--request)
               (lambda (_session-id _method _path cb &optional _data)
                 (funcall cb 200 nil))))
      (omnigent-sessions--select-workspace
       omnigent-transport--generation
       "host"
       "Host"
       (lambda (_) (setq selected t))
       nil
       200
       nil)
      (should-not selected)
      (should (= (length errors) 1)))))


(ert-deftest
    omnigent-sessions-list-keeps-watched-roots-until-unwatched
    ()
  "Merge watched server rows outside the fetched list and drop them after close."
  (let ((omnigent-sessions '(((id . "watched") (title . "Keep"))))
        (omnigent-sessions--refresh-number 1)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions--buffers nil))
    (cl-letf (((symbol-function 'omnigent-sessions-refresh-projects)
               #'ignore))
      (with-temp-buffer
        (setq omnigent-sessions--buffers
              (list (cons "watched" (current-buffer))))
        (omnigent-sessions--refreshed
         1 200
         '((data . [((id . "fetched"))])))
        (should
         (equal
          (mapcar
           (lambda (row) (alist-get 'id row)) omnigent-sessions)
          '("watched" "fetched")))
        (setq omnigent-sessions--buffers nil)
        (omnigent-sessions--refreshed
         1 200
         '((data . [((id . "fetched"))])))
        (should (equal omnigent-sessions '(((id . "fetched")))))))))

(ert-deftest omnigent-sessions-watch-frame-adds-missing-root-row ()
  "Use watched snapshot rows even if the bounded REST list omitted them."
  (let ((omnigent-sessions nil)
        (omnigent-sessions-frame-hook nil)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions--buffers nil))
    (with-temp-buffer
      (setq omnigent-sessions--buffers
            (list (cons "watched" (current-buffer))))
      (cl-letf (((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (omnigent-sessions--frame
         '((type . "snapshot")
           (items . [((id . "watched") (title . "Keep"))])))
        (should
         (equal
          omnigent-sessions
          '(((id . "watched") (title . "Keep")))))))))

(ert-deftest omnigent-sessions-host-list-supplies-resolver-metadata ()
  "Pass the session row and current connection's host record to the resolver."
  (let* ((omnigent-workspace--host-records nil)
         (omnigent-transport--generation 1)
         (session
          '((id . "session")
            (host_id . "runner")
            (workspace . "/repo")
            (title . "Review")))
         (host
          '((host_id . "runner")
            (name . "runner.example")
            (sandbox_provider . "modal")
            (status . "online")))
         received
         (omnigent-host-address-function
          (lambda (context)
            (setq received context)
            (if (alist-get 'host context)
                "runner.example"
              "127.0.0.1"))))
    (omnigent-sessions--select-host
     1 #'ignore nil 200 `((hosts . [,host])) nil nil t)
    (should
     (equal
      (omnigent-workspace-default-directory session)
      "/ssh:runner.example:/repo/"))
    (should (equal received (cons (cons 'host host) session)))
    (with-temp-buffer
      (setq-local omnigent-conversation--workspace-context session)
      (let ((default-directory
             (omnigent-workspace-default-directory)))
        (should
         (equal default-directory "/ssh:runner.example:/repo/"))))
    (cl-incf omnigent-transport--generation)
    (should
     (equal (omnigent-workspace-default-directory session) "/repo/"))
    (should (equal received session))))

(provide 'omnigent-sessions-test)
;;; omnigent-sessions-test.el ends here

(ert-deftest omnigent-sessions-workspace-uses-matching-host-default ()
  "Offer the session workspace only on its execution host."
  (dolist (host '("host-a" "host-b"))
    (let (default)
      (cl-letf (((symbol-function
                  'omnigent-sessions--workspace-directories)
                 (lambda (_host _path callback &rest _)
                   (funcall callback 200 nil)))
                ((symbol-function 'completing-read)
                 (lambda (_prompt
                          _table
                          _predicate
                          _require
                          _initial
                          _history
                          value
                          &rest
                          _)
                   (setq default value)
                   "/chosen"))
                ((symbol-function 'omnigent-transport-request)
                 #'ignore))
        (omnigent-sessions--select-host
         omnigent-transport--generation
         #'ignore
         '((host_id . "host-a") (workspace . "/original"))
         200
         `((hosts . [((host_id . ,host) (status . "online"))])))
        (should
         (equal default (and (equal host "host-a") "/original")))))))

(ert-deftest omnigent-sessions-turn-end-refreshes-only-session-tree ()
  "Refresh metadata and discover descendant PRs without fetching the root list."
  (let ((omnigent-sessions
         '(((id . "parent") (title . "Old")) ((id . "other"))))
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        (omnigent-session--resource-checked
         (make-hash-table :test 'equal))
        (omnigent-sessions-updates nil)
        metadata-callback
        child-requests
        pr-requests)
    (with-temp-buffer
      (let ((omnigent-sessions--buffers
             (list (cons "parent" (current-buffer)))))
        (cl-letf (((symbol-function 'omnigent-transport--request)
                   (lambda (id method path callback)
                     (should (equal id "parent"))
                     (should (equal method "GET"))
                     (should
                      (equal
                       path
                       "/v1/sessions/parent?include_items=false"))
                     (setq metadata-callback callback)))
                  ((symbol-function
                    'omnigent-transport-list-child-sessions)
                   (lambda (id callback &optional _after)
                     (push (cons id callback) child-requests)))
                  ((symbol-function
                    'omnigent-session--refresh-pull-requests)
                   (lambda (id) (push id pr-requests)))
                  ((symbol-function 'omnigent-session-render)
                   #'ignore))
          (omnigent-sessions-refresh-after-turn "parent")
          (should (equal pr-requests '("parent")))
          (funcall metadata-callback
                   200
                   '((id . "parent") (title . "New")))
          (should
           (equal
            (alist-get
             'title (omnigent-sessions-row "parent"))
            "New"))
          (funcall (cdr (assoc "parent" child-requests))
                   200
                   '((data
                      .
                      [((id . "child")
                        (parent_session_id . "parent"))])))
          (funcall (cdr (assoc "child" child-requests))
                   200
                   '((data
                      .
                      [((id . "grandchild")
                        (parent_session_id . "child"))])))
          (should
           (equal pr-requests '("grandchild" "child" "parent")))
          (should
           (equal (mapcar #'car child-requests) pr-requests)))))))

(ert-deftest
    omnigent-sessions-unknown-websocket-children-refresh-parent-once
    ()
  "Refresh a parent once for unknown children and patch known child rows."
  (let ((omnigent-sessions nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions--revision 0)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        requests)
    (with-temp-buffer
      (setq omnigent-sessions--buffers
            (list (cons "parent" (current-buffer))))
      (puthash
       "parent" '(((id . "known"))) omnigent-sessions--children)
      (cl-letf (((symbol-function 'omnigent-sessions-refresh-children)
                 (lambda (id) (push id requests))))
        (omnigent-sessions--frame
         '((type . "snapshot")
           (items . [((id . "a") (parent_session_id . "parent"))])))
        (should-not requests)
        (omnigent-sessions--frame
         '((type . "changed")
           (items
            .
            [((id . "known")
              (parent_session_id . "parent") (status . "running"))])))
        (should-not requests)
        (should
         (equal
          (alist-get
           'status (omnigent-sessions-row "known"))
          "running"))
        (omnigent-sessions--frame
         '((type . "changed")
           (items
            .
            [((id . "a") (parent_session_id . "parent"))
             ((id . "b") (parent_session_id . "parent"))
             ((id . "c") (parent_session_id . "closed"))])))
        (should (equal requests '("parent")))))))

(ert-deftest
    omnigent-sessions-child-refresh-pages-and-drops-closed-requests
    ()
  "Reconcile child pages and keep known children watched after closing the parent."
  (let ((omnigent-sessions--buffers nil)
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions--watched-ids nil)
        (omnigent-sessions-updates 'updates)
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        (parent (generate-new-buffer " *parent*"))
        (child (generate-new-buffer " *child*"))
        requests)
    (cl-letf (((symbol-function
                'omnigent-transport-set-session-updates-watch)
               #'ignore)
              ((symbol-function
                'omnigent-transport-list-child-sessions)
               (lambda (id callback &optional after)
                 (push (list id callback after) requests))))
      (unwind-protect
          (progn
            (omnigent-sessions-register-buffer "parent" parent)
            (omnigent-sessions-refresh-children "parent")
            (omnigent-sessions-refresh-children "parent")
            (should (= (length requests) 1))
            (funcall (cadar requests)
                     200
                     '((data . [((id . "child"))])
                       (has_more . t)
                       (last_id . "child")))
            (should (equal (caddar requests) "child"))
            (omnigent-sessions--frame
             '((type . "changed")
               (items
                .
                [((id . "child")
                  (parent_session_id . "parent")
                  (pending_elicitations_count . 1))])))
            (funcall (cadar requests)
                     200
                     '((data . [((id . "sibling"))])))
            (should (= (length requests) 3))
            (should
             (equal
              omnigent-sessions--watched-ids
              '("child" "parent" "sibling")))
            (should
             (= (alist-get
                 'pending_elicitations_count
                 (omnigent-sessions-row "child"))
                1))
            (omnigent-sessions-register-buffer "child" child)
            (kill-buffer parent)
            (should
             (equal
              omnigent-sessions--watched-ids '("child" "sibling")))
            (funcall (cadar requests) 200 '((data . [])))
            (should
             (= (length (omnigent-sessions-children "parent")) 2)))
        (when (buffer-live-p parent)
          (kill-buffer parent))
        (when (buffer-live-p child)
          (kill-buffer child))))))

(ert-deftest omnigent-sessions-first-child-fetch-preserves-removal ()
  "Keep a removed child out of the first response for its parent."
  (let ((omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        response)
    (with-temp-buffer
      (cl-letf (((symbol-function
                  'omnigent-transport-list-child-sessions)
                 (lambda (_id callback &optional _cursor)
                   (setq response callback))))
        (omnigent-sessions--refresh-children
         "parent" (current-buffer))
        (omnigent-sessions--frame
         '((type . "removed") (ids . ["gone"])))
        (funcall response
                 200
                 '((data . [((id . "gone")) ((id . "kept"))])))
        (should
         (equal
          (omnigent-sessions-children "parent")
          '(((id . "kept")))))))))

(ert-deftest omnigent-sessions-project-refresh-updates-known-projects
    ()
  "Refresh known names, refetch loaded pages, and forget deleted projects."
  (let ((omnigent-sessions
         '(((id . "one") (project_id . "gone"))
           ((id . "two") (project_id . "referenced"))))
        (omnigent-sessions-projects
         '(((id . "kept") (name . "Old"))
           ((id . "gone") (name . "Gone"))))
        (omnigent-sessions--project-catalog nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-more
         (make-hash-table :test 'equal))
        (omnigent-sessions--missing-projects
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        response
        name)
    (puthash "kept" (list 20 [] nil) omnigent-sessions--project-lists)
    (puthash "gone" (list 20 [] nil) omnigent-sessions--project-lists)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional _body)
                 (should
                  (equal (list method path) '("GET" "/v1/projects")))
                 (setq response callback)))
              ((symbol-function 'omnigent-transport-list-sessions)
               (lambda (_callback project _limit)
                 (setq name project))))
      (omnigent-sessions-refresh-projects)
      (should response)
      (funcall response
               200
               '((data
                  .
                  [((id . "unselected") (name . "Unselected"))
                   ((id . "referenced") (name . "Referenced"))
                   ((id . "kept") (name . "New"))])))
      (should (equal name "New"))
      (should
       (equal
        omnigent-sessions-projects
        '(((id . "kept") (name . "New"))
          ((id . "referenced") (name . "Referenced")))))
      (omnigent-sessions-read-projects
       (lambda (catalog)
         (should (equal "unselected" (alist-get 'id (car catalog))))))
      (should-not (gethash "gone" omnigent-sessions--project-lists))
      (should
       (eq
        'unassigned
        (omnigent-sessions-project-key (car omnigent-sessions)))))))

(ert-deftest
    omnigent-sessions-project-invalidation-rejects-old-catalog
    ()
  "Keep an obsolete catalog from restoring a deleted project."
  (let ((omnigent-sessions-projects
         '(((id . "gone") (name . "Gone"))))
        (omnigent-sessions--project-catalog nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-more
         (make-hash-table :test 'equal))
        (omnigent-sessions--missing-projects
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        requests
        result)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method _path callback &optional _body)
                 (push callback requests))))
      (omnigent-sessions-read-projects
       (lambda (projects) (setq result (cons 'picker projects))))
      (omnigent-sessions--frame '((type . "projects_changed")))
      (should (= 2 (length requests)))
      (funcall (car requests) 200 '((data . [])))
      (funcall (cadr requests)
               200
               '((data . [((id . "gone") (name . "Gone"))])))
      (should (equal omnigent-sessions--project-catalog []))
      (should-not omnigent-sessions-projects)
      (should (equal result '(picker))))))

(ert-deftest omnigent-sessions-delayed-archive-preserves-live-status
    ()
  "Apply the archive flag and preserve live fields during the write."
  (let ((omnigent-sessions '(((id . "one") (status . "running"))))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        (omnigent-sessions-frame-hook nil)
        response
        refreshed)
    (cl-letf (((symbol-function
                'omnigent-transport-set-session-archived)
               (lambda (_id _archived callback)
                 (setq response callback)))
              ((symbol-function 'omnigent-session-refresh)
               (lambda () (setq refreshed t))))
      (omnigent-sessions--write-archive "one" t #'ignore)
      (omnigent-sessions--frame
       '((type . "changed")
         (items . [((id . "one") (status . "idle"))])))
      (funcall response
               200
               '((id . "one") (archived . t) (status . "running")))
      (should-not (omnigent-sessions-row "one"))
      (let ((row (omnigent-sessions--cached-row "one")))
        (should (eq t (alist-get 'archived row)))
        (should (equal "idle" (alist-get 'status row))))
      (should refreshed))))

(ert-deftest omnigent-sessions-project-delete-ignores-stale-details ()
  "Ignore a late detail response for a project that was deleted."
  (let ((omnigent-sessions-projects
         '(((id . "gone") (name . "Gone"))))
        (omnigent-sessions--project-generation 0)
        (omnigent-sessions--project-request nil)
        (omnigent-sessions--project-catalog nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-more
         (make-hash-table :test 'equal))
        (omnigent-sessions--missing-projects
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        detail
        deleted
        catalog)
    (cl-letf (((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional _body)
                 (pcase (list method path)
                   ('("GET" "/v1/projects/gone")
                    (setq detail callback))
                   ('("DELETE" "/v1/projects/gone")
                    (setq deleted callback))
                   ('("GET" "/v1/projects") (setq catalog callback))
                   (_ (ert-fail (list method path)))))))
      (omnigent-sessions-delete-project "gone")
      (omnigent-sessions--delete-empty-project "gone")
      (funcall deleted 204 nil)
      (funcall detail 200 '((id . "gone") (name . "Gone")))
      (funcall catalog 200 '((data . [])))
      (should-not omnigent-sessions-projects))))

(ert-deftest omnigent-sessions-delayed-writes-preserve-removal ()
  "Keep removed rows out of the list after an archive or move response."
  (dolist (action '(archive move))
    (let ((omnigent-sessions '(((id . "gone") (status . "idle"))))
          (omnigent-sessions--writes nil)
          (omnigent-sessions--children (make-hash-table :test 'equal))
          (omnigent-sessions--child-requests
           (make-hash-table :test 'equal))
          (omnigent-sessions--project-lists
           (make-hash-table :test 'equal))
          (omnigent-sessions-change-hook nil)
          (omnigent-sessions-frame-hook nil)
          response
          status)
      (cl-letf (((symbol-function
                  'omnigent-sessions--close-conversation)
                 (lambda (_id)
                   (ert-fail "Removed conversation must stay open")))
                ((symbol-function
                  'omnigent-transport-set-session-archived)
                 (lambda (_id _archived callback)
                   (setq response callback)))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path callback _data)
                   (setq response callback))))
        (if (eq action 'archive)
            (omnigent-sessions--write-archive
             "gone" t (lambda (code &rest _) (setq status code)))
          (omnigent-sessions-move
           "gone"
           "target"
           (lambda (code &rest _) (setq status code))))
        (omnigent-sessions--frame
         '((type . "removed") (ids . ["gone"])))
        (funcall response
                 200
                 '((id . "gone")
                   (archived . t)
                   (project_id . "target")))
        (should (= 200 status))
        (should-not omnigent-sessions)))))

(ert-deftest
    omnigent-sessions-overlapping-writes-refresh-retained-children
    ()
  "Reconcile a closed parent's retained child when write responses overlap."
  (let ((omnigent-sessions nil)
        (omnigent-sessions--buffers nil)
        (omnigent-sessions--writes nil)
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions-change-hook nil)
        writes
        reads)
    (puthash
     "parent"
     '(((id . "child") (parent_session_id . "parent")))
     omnigent-sessions--children)
    (cl-letf (((symbol-function
                'omnigent-transport-set-session-archived)
               (lambda (_id _archived callback)
                 (push callback writes)))
              ((symbol-function
                'omnigent-transport-list-child-sessions)
               (lambda (id callback &optional _cursor)
                 (should (equal "parent" id))
                 (push callback reads))))
      (omnigent-sessions--write-archive "child" t #'ignore)
      (omnigent-sessions--write-archive "child" nil #'ignore)
      (funcall (car writes) 204 nil)
      (funcall (cadr writes) 204 nil)
      (should (= 1 (length reads)))
      (funcall (car reads) 200 '((data . [])))
      (should (= 2 (length reads)))
      (funcall (car reads)
               200
               '((data
                  .
                  [((id . "child")
                    (parent_session_id . "parent")
                    (archived . :json-false))])))
      (should
       (eq
        :json-false
        (alist-get 'archived (omnigent-sessions-row "child")))))))

(ert-deftest omnigent-sessions-create-uses-selected-row-location ()
  "Honor the managed default from a row and reuse its location in external mode."
  (let ((omnigent-sessions
         '(((id . "external")
            (host_id . "remote-host")
            (runner_id . "external-runner")
            (workspace . "/remote/repo"))
           ((id . "managed") (sandbox_profile (id . "profile")))))
        (sandbox
         '((host_id . "sandbox-host") (workspace . "/sandbox/repo")))
        (omnigent-session-default-host-type "managed")
        (omnigent-session-default-host "configured-host")
        (omnigent-session-default-workspace "/configured")
        (omnigent-session-default-sandbox
         '((sandbox_profile_id . "configured-profile")))
        (omnigent-session-default-agent "Agent")
        (omnigent-session-agent-overrides
         '(("Agent" . ((git (branch_name . "new-branch"))))))
        (omnigent--create-draft nil)
        (omnigent--create-draft-agent-overrides nil)
        payload)
    (cl-letf
        (((symbol-function 'omnigent--create-menu)
          (lambda () (should (omnigent--create-managed-p))))
         ((symbol-function 'omnigent-sessions--read-workspace)
          (lambda (&rest _) (ert-fail "Unexpected workspace picker")))
         ((symbol-function 'hack-dir-local-variables-non-file-buffer)
          (lambda () (ert-fail "Unexpected directory-local lookup")))
         ((symbol-function 'omnigent-transport-get-session)
          (lambda (id callback)
            (should (equal id "managed"))
            (funcall callback 200 sandbox)))
         ((symbol-function 'omnigent-transport-request)
          (lambda (method path callback &optional data)
            (pcase (list method path)
              ('("GET" "/v1/agents")
               (funcall callback
                        200
                        '((data
                           . [((id . "agent") (name . "Agent"))]))))
              ('("GET"
                 "/v1/hosts/remote-host/worktrees?path=%2Fremote%2Frepo")
               (funcall callback 400 nil))
              ('("GET"
                 "/v1/hosts/sandbox-host/worktrees?path=%2Fsandbox%2Frepo")
               (funcall callback 400 nil))
              ('("GET" "/v1/info") (funcall callback 200 nil))
              ('("POST" "/v1/sessions") (setq payload data))
              (_ (ert-fail (list method path)))))))
      (dolist (row omnigent-sessions)
        (let ((location
               (if (equal (alist-get 'id row) "managed")
                   sandbox
                 row)))
          (with-temp-buffer
            (omnigent-session-mode)
            (should (equal default-directory (expand-file-name "~/")))
            (let ((inhibit-read-only t))
              (insert
               (propertize "Session"
                           'omnigent-session-id
                           (alist-get 'id row))))
            (goto-char (point-min))
            (setq payload nil)
            (omnigent-sessions-create)
            (should
             (equal (cdr (assoc "host_type" payload)) "managed"))
            (should-not (assoc "host_id" payload))
            (let ((omnigent-session-default-host-type "external"))
              (omnigent-sessions-create))
            (should
             (equal (cdr (assoc "host_type" payload)) "external"))
            (should
             (equal
              (cdr (assoc "host_id" payload))
              (alist-get 'host_id location)))
            (should
             (equal
              (cdr (assoc "workspace" payload))
              (alist-get 'workspace location)))
            (should-not (assoc "runner_id" payload))
            (should-not (assoc "git" payload))
            (should-not (assoc "sandbox_profile_id" payload))
            (setq payload nil)
            (omnigent-sessions-create '(4))
            (omnigent--create-submit)
            (should
             (equal (cdr (assoc "host_type" payload)) "managed"))
            (should
             (equal
              (cdr (assoc "sandbox_profile_id" payload))
              "configured-profile"))
            (should-not (assoc "host_id" payload))
            (should-not (assoc "workspace" payload))))))))

(ert-deftest
    omnigent-sessions-confirmed-move-updates-only-affected-projects
    ()
  "Move the confirmed row between loaded projects without a root list request."
  (let* ((row
          '((id . "one") (title . "Before") (project_id . "source")))
         (omnigent-sessions (list row '((id . "unrelated"))))
         (omnigent-sessions--project-lists
          (make-hash-table :test 'equal))
         (omnigent-sessions--missing-projects
          (make-hash-table :test 'equal))
         (omnigent-sessions--refresh-number 0)
         confirm
         projects)
    (puthash
     "source"
     (list 20 (list row) nil)
     omnigent-sessions--project-lists)
    (puthash
     "target" (list 20 [] nil) omnigent-sessions--project-lists)
    (puthash
     "unrelated" (list 20 [] nil) omnigent-sessions--project-lists)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method _path callback &optional _data)
                 (setq confirm callback)))
              ((symbol-function 'omnigent-session-refresh)
               (lambda () (ert-fail "Unexpected root list request")))
              ((symbol-function 'omnigent-sessions-fetch-project)
               (lambda (key _limit) (push key projects)))
              ((symbol-function 'omnigent-sessions-refresh-projects)
               #'ignore)
              ((symbol-function 'omnigent-session-render) #'ignore))
      (omnigent-sessions-move "one" "target")
      (should
       (equal
        (alist-get
         'project_id (omnigent-sessions-row "one"))
        "source"))
      (funcall confirm
               200
               '((id . "one")
                 (project_id . "target")
                 (title . "Confirmed")))
      (should (equal (sort projects #'string<) '("source" "target")))
      (should
       (equal
        (alist-get 'title (omnigent-sessions-row "one")) "Before"))
      (should
       (equal
        (cadr
         (gethash "source" omnigent-sessions--project-lists))
        [])))))

(ert-deftest omnigent-sessions-create-uses-main-worktree ()
  "Use the main checkout with or without a fresh branch."
  (let ((omnigent-session-default-host-type "external")
        (omnigent-session-default-host "host")
        (omnigent-session-default-workspace "/linked")
        (omnigent--create-draft nil)
        (omnigent--create-draft-agent-overrides nil)
        payload)
    (cl-letf (((symbol-function 'omnigent-sessions--read-agent)
               (lambda (_generation callback &rest _)
                 (funcall callback
                          '((id . "agent") (name . "Agent")))))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (pcase (list method path)
                   ('("GET" "/v1/hosts/host/worktrees?path=%2Flinked")
                    (funcall callback
                             200
                             '((data
                                .
                                [((path . "/main") (is_main . t))
                                 ((path . "/linked")
                                  (branch . "linked"))]))))
                   ('("POST" "/v1/sessions") (setq payload data))
                   (_ (ert-fail (list method path)))))))
      (dolist (omnigent-session-use-random-worktree '(t nil))
        (omnigent-sessions-create)
        (should (equal (cdr (assoc "workspace" payload)) "/main"))
        (should
         (equal
          (alist-get
           'workspace (cdr omnigent--create-draft))
          "/main"))
        (if omnigent-session-use-random-worktree
            (should
             (string-match-p
              "\\`worktree-[0-9a-f]\\{8\\}\\'"
              (alist-get 'branch_name (cdr (assoc "git" payload)))))
          (should-not (assoc "git" payload)))
        (should-not (assoc "worktree_selection" payload))))))

(ert-deftest omnigent-sessions-create-selects-an-existing-worktree ()
  "Use an existing checkout when the user overrides the random default."
  (let* ((omnigent-session-use-random-worktree t)
         (omnigent--create-draft
          (cons
           omnigent-transport--generation
           '((host_type . "external")
             (host_id . "host")
             (workspace . "/main")
             (agent_id . "agent"))))
         (lookups 0)
         payload)
    (cl-letf (((symbol-function 'omnigent--create-menu) #'ignore)
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should (assoc "Current (/main)" choices))
                 (should
                  (seq-some
                   (lambda (choice)
                     (string-prefix-p "New worktree" (car choice)))
                   choices))
                 "other (/other)"))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (pcase (list method path)
                   ('("GET" "/v1/hosts/host/worktrees?path=%2Fmain")
                    (cl-incf lookups)
                    (funcall callback
                             200
                             '((data
                                .
                                [((path . "/main") (is_main . t))
                                 ((path . "/other")
                                  (branch . "other"))]))))
                   ('("POST" "/v1/sessions") (setq payload data))
                   (_ (ert-fail (list method path)))))))
      (omnigent--create-worktree)
      (omnigent--create-submit)
      (should (= lookups 1))
      (should (equal (cdr (assoc "workspace" payload)) "/other"))
      (should
       (equal
        (cdr (assoc "git" payload))
        '((branch_name . "other") (existing_worktree . t)))))))

(ert-deftest omnigent-sessions-create-selects-managed-repositories ()
  "Get GitHub repository choices and send clone URLs for a managed draft."
  (let* ((omnigent-session-use-random-worktree t)
         (omnigent--create-draft
          (cons
           omnigent-transport--generation
           '((host_type . "managed")
             (agent_id . "agent")
             (host_id . "external")
             (workspace . "/external")
             (sandbox_profile_id . "profile"))))
         payload)
    (cl-letf (((symbol-function 'omnigent--create-menu) #'ignore)
              ((symbol-function 'completing-read-multiple)
               (lambda (_prompt choices &rest _)
                 (should (assoc "org/repo" choices))
                 '("org/repo"
                   "https://example.org/manual.git#topic")))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &optional data)
                 (pcase (list method path)
                   ('("GET" "/v1/info")
                    (funcall callback
                             200
                             '((enabled_connections . ["github"]))))
                   ('("GET" "/v1/connections/github/repos")
                    (funcall
                     callback
                     200
                     '((connected . t)
                       (repos
                        .
                        [((full_name . "org/repo")
                          (clone_url
                           . "https://github.com/org/repo.git"))]))))
                   ('("POST" "/v1/sessions") (setq payload data))
                   (_ (ert-fail (list method path)))))))
      (omnigent--create-repository)
      (omnigent--create-submit)
      (should
       (equal
        (cdr (assoc "workspaces" payload))
        ["https://github.com/org/repo.git"
         "https://example.org/manual.git#topic"]))
      (should-not (assoc "host_id" payload))
      (should-not (assoc "workspace" payload))
      (should-not (assoc "git" payload)))))

(ert-deftest omnigent-sessions-toggle-archive-worktree-cleanup ()
  "Request cleanup only for newly archived worktrees when both options apply."
  (dolist (case
           '((t t t :json-false t)
             (nil t t :json-false nil)
             (t nil t :json-false nil)
             (t t nil :json-false nil)
             (t t t t nil)))
    (pcase-let ((`(,random-worktree
                   ,cleanup ,supported ,state ,delete)
                 case))
      (let ((omnigent-session-use-random-worktree random-worktree)
            (omnigent-remove-worktree-if-archive cleanup)
            writes)
        (cl-letf (((symbol-function
                    'omnigent-transport-list-child-sessions)
                   (lambda (id callback &optional _after)
                     (funcall callback
                              200
                              (if (equal id "root")
                                  '((data . [((id . "child"))]))
                                '((data . []))))))
                  ((symbol-function 'omnigent-transport--request)
                   (lambda (id method path callback &optional data)
                     (cond
                      ((string-suffix-p "/side_chats" path)
                       (funcall callback 200 '((data . []))))
                      ((equal path "/v1/info")
                       (funcall callback
                                200
                                `((archive_worktree_cleanup
                                   . ,supported))))
                      ((equal method "GET")
                       (funcall callback
                                200
                                `((archived . ,state)
                                  (git_branch
                                   .
                                   ,(when (equal id "child")
                                      "worktree-example")))))
                      (t
                       (push (cons
                              id
                              (alist-get "delete_worktree" data
                                         nil
                                         nil
                                         #'equal))
                             writes)
                       (funcall callback 200 data))))))
          (omnigent-sessions-toggle-archive
           "root" (lambda (status _body) (should (= status 200))))
          (should (equal writes `(("root") ("child" . ,delete)))))))))

(ert-deftest omnigent-sessions-create-from-project-row ()
  "Use the project repository or select a known external main worktree."
  (let* ((repo "https://github.com/example/project")
         (omnigent-sessions-projects
          `(((id . "project") (config (repository (url . ,repo))))))
         (omnigent-sessions
          '(((id . "one")
             (project_id . "project")
             (host_id . "host")
             (workspace . "/task-one"))
            ((id . "two")
             (project_id . "project")
             (host_id . "host")
             (workspace . "/task-two"))
            ((id . "three")
             (project_id . "project")
             (host_id . "sandbox")
             (workspace . "/sandbox"))
            ((id . "four")
             (project_id . "project")
             (host_id . "offline")
             (workspace . "/offline"))
            ((id . "five")
             (project_id . "other")
             (host_id . "host")
             (workspace . "/other"))))
         (omnigent-sessions--project-lists
          (make-hash-table :test 'equal))
         (omnigent-session-default-host "global")
         (omnigent-session-default-workspace "/global")
         (omnigent-session-default-sandbox
          '((workspaces . ("https://github.com/example/global"))))
         (omnigent--create-draft nil)
         (omnigent--create-draft-agent-overrides nil)
         (second-main "/main")
         (requests nil)
         (menu nil)
         (finished nil))
    (cl-letf (((symbol-function 'omnigent--create-submit)
               (lambda () (setq finished t)))
              ((symbol-function 'omnigent--create-open-menu)
               (lambda () (setq menu t)))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should (= (length choices) 2))
                 (caar (last choices))))
              ((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &rest _)
                 (should (equal method "GET"))
                 (push path requests)
                 (pcase path
                   ("/v1/hosts"
                    (funcall callback
                             200
                             '((hosts
                                .
                                [((host_id . "host")
                                  (status . "online"))
                                 ((host_id . "sandbox")
                                  (status . "online")
                                  (sandbox_provider . "test"))
                                 ((host_id . "offline")
                                  (status . "offline"))]))))
                   ("/v1/hosts/host/worktrees?path=%2Ftask-one"
                    (funcall callback
                             200
                             '((data
                                .
                                [((path . "/main") (is_main . t))]))))
                   ("/v1/hosts/host/worktrees?path=%2Ftask-two"
                    (funcall callback
                             200
                             `((data
                                .
                                [((path . ,second-main)
                                  (is_main . t))]))))
                   (_ (ert-fail path))))))
      (with-temp-buffer
        (let ((major-mode 'omnigent-session-mode))
          (insert
           (propertize "Project" 'omnigent-session-project "project"))
          (goto-char (point-min))
          (let ((omnigent-session-default-host-type "managed"))
            (omnigent-sessions-create t)
            (should menu)
            (should
             (equal
              (alist-get
               'workspaces (cdr omnigent--create-draft))
              (vector repo)))
            (should-not requests))
          (let ((omnigent-session-default-host-type "external"))
            (omnigent-sessions-create)
            (should finished)
            (should (= (length requests) 3))
            (should
             (equal
              (alist-get
               'project_id (cdr omnigent--create-draft))
              "project"))
            (should
             (equal
              (alist-get
               'host_id (cdr omnigent--create-draft))
              "host"))
            (should
             (equal
              (alist-get
               'workspace (cdr omnigent--create-draft))
              "/main"))
            (setq second-main "/second")
            (omnigent-sessions-create)
            (should
             (equal
              (alist-get
               'workspace (cdr omnigent--create-draft))
              "/second"))
            (let ((omnigent-sessions nil)
                  (requests nil))
              (omnigent-sessions-create)
              (should-not requests)
              (should-not
               (alist-get 'host_id (cdr omnigent--create-draft)))
              (should-not
               (alist-get
                'workspace (cdr omnigent--create-draft))))))))))

(ert-deftest omnigent-sessions-host-disk-labels ()
  "Show warnings inline without changing the selected host ID."
  (let (selected)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should
                  (equal
                   choices
                   '(("A [Low disk space]" . "a")
                     ("B [Disk almost full]" . "b")
                     ("C" . "c")
                     ("D" . "d"))))
                 (caar choices)))
              ((symbol-function 'display-warning)
               (lambda (&rest _) (ert-fail "Unexpected popup"))))
      (omnigent-sessions--select-host
       omnigent-transport--generation
       (lambda (id) (setq selected id))
       nil
       200
       '((hosts
          .
          [((host_id . "a")
            (name . "A") (status . "online")
            (disk_status . ((level . "low"))))
           ((host_id . "b")
            (name . "B")
            (status . "online")
            (disk_status . ((level . "critical"))))
           ((host_id . "c") (name . "C") (status . "online"))
           ((host_id . "d")
            (name . "D")
            (status . "online")
            (disk_status . ((level . "normal"))))]))
       nil
       nil
       t)
      (should (equal selected "a")))))

(ert-deftest omnigent-sessions-auto-host-disk-warning ()
  "Report low space after workspace selection succeeds, never on cancellation."
  (let (events
        finish)
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args)
                 (push (apply #'format fmt args) events)))
              ((symbol-function
                'omnigent-sessions--workspace-directories)
               (lambda (_host _path callback)
                 (funcall callback 200 nil)))
              ((symbol-function 'omnigent-sessions--select-workspace)
               (lambda (_gen _id _label callback &rest _)
                 (setq finish callback))))
      (omnigent-sessions--select-host
       omnigent-transport--generation
       (lambda (target) (push target events))
       nil
       200
       '((hosts
          .
          [((host_id . "a")
            (name . "A") (status . "online")
            (disk_status . ((level . "low"))))])))
      (should (equal events '("Reading workspaces on A...")))
      (setq events nil)
      (funcall finish nil)
      (should (equal events '(nil)))
      (funcall finish '("a" . "/repo"))
      (should
       (equal events '("Low disk space on A" ("a" . "/repo") nil))))))
