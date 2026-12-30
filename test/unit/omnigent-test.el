;;; omnigent-test.el --- Tests for Omnigent entry points -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-session-pr-links-refresh-after-uncertain-write
    ()
  "Read the current links even when the server response is lost."
  (let ((omnigent-session--pull-requests-pending
         (make-hash-table :test 'equal))
        requests
        refreshed)
    (puthash "s" 'stale omnigent-session--pull-requests-pending)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id method path callback &optional data)
                 (push (list method path data) requests)
                 (funcall callback nil nil)))
              ((symbol-function
                'omnigent-session--refresh-pull-requests)
               (lambda (id)
                 (should-not
                  (gethash
                   id omnigent-session--pull-requests-pending))
                 (push id refreshed))))
      (omnigent--change-pr-link "s" "https://example.org/1" t)
      (should (equal (caar requests) "POST"))
      (should
       (equal
        (alist-get 'url (nth 2 (car requests)))
        "https://example.org/1"))
      (omnigent--change-pr-link "s" "https://example.org/1" nil)
      (should (equal (caar requests) "DELETE"))
      (should
       (string-suffix-p
        "?url=https%3A%2F%2Fexample.org%2F1" (cadar requests)))
      (should (equal refreshed '("s" "s")))
      (should (= (length requests) 2)))))

(ert-deftest omnigent-session-pr-state-permissions ()
  "Limit PR changes to advertised methods, the matching URL and the owner."
  (let ((info
         (copy-tree
          '((provider . "github")
            (pr (url . "url") (state . "OPEN") (is_draft . t)))))
        (methods ["SetPullRequestDraft" "SetPullRequestState"]))
    (should
     (equal
      (omnigent--pr-changes "url" methods info) '(:close :ready)))
    (should
     (equal
      (omnigent--pr-changes
       "url" ["SetPullRequestState"] info)
      '(:close)))
    (should-not (omnigent--pr-changes "other" methods info))
    (should-not
     (omnigent--pr-changes
      "url" methods
      (cons '(owner_only_changes . t) info)))
    (setf (alist-get 'state (alist-get 'pr info)) "CLOSED")
    (should
     (equal (omnigent--pr-changes "url" methods info) '(:reopen)))
    (setf (alist-get 'state (alist-get 'pr info)) "MERGED")
    (should-not (omnigent--pr-changes "url" methods info))))

(ert-deftest omnigent-session-pr-merge-route ()
  "Never infer direct merge from missing, stale or ambiguous queue data."
  (let ((methods
         ["EnqueuePullRequest"
          "DequeuePullRequest"
          "GetMergeOptions"
          "MergePullRequest"])
        (queue
         (list
          '(pr_url . "url")
          '(head_sha . "sha")
          '(queued . :json-false))))
    (should-not (omnigent--pr-merge-route "url" "sha" methods queue))
    (push '(enabled . :json-false) queue)
    (should
     (eq (omnigent--pr-merge-route "url" "sha" methods queue) :merge))
    (should-not (omnigent--pr-merge-route "url" "new" methods queue))
    (should-not
     (omnigent--pr-merge-route
      "url" "sha" ["MergePullRequest"] queue))
    (push '(enabled . t) queue)
    (should
     (eq
      (omnigent--pr-merge-route "url" "sha" methods queue)
      :enqueue))
    (push '(queued . t) queue)
    (should
     (eq
      (omnigent--pr-merge-route "url" "sha" methods queue)
      :dequeue))))

(ert-deftest omnigent-session-pr-merge-pins-head ()
  "Send only an offered merge method with the confirmed PR head."
  (let (sent)
    (cl-letf (((symbol-function 'omnigent--pr-read)
               (lambda (_row method callback)
                 (should (equal method "GetMergeOptions"))
                 (funcall callback '((methods . ["squash"])))))
              ((symbol-function 'completing-read)
               (lambda (&rest _) "squash"))
              ((symbol-function 'yes-or-no-p) (lambda (_) t))
              ((symbol-function 'omnigent--pr-write)
               (lambda (_row method fields)
                 (setq sent (cons method fields)))))
      (omnigent--pr-merge
       '("s" . "url")
       :merge "sha" omnigent-transport--generation)
      (should
       (equal
        sent
        '("MergePullRequest"
          (mergeMethod . "squash")
          (expectedHeadOid . "sha")))))))

(ert-deftest omnigent-session-default-actions ()
  "Check the default row commands and their Transient keys."
  (dolist (case
           `((,omnigent-session-project-actions
              ("r" "k")
              omnigent-session-rename-project
              omnigent-session-delete-project)
             (,omnigent-session-actions
              ("r" "k" "d" "D" "l" "m" "h" "a" "o")
              omnigent-rename-session
              omnigent-session-delete-at-point
              omnigent-workspace-diff
              omnigent-workspace-commit-diff
              omnigent-session-link-pr
              omnigent-session-move-session
              omnigent-session-move-to-host
              omnigent-session-archive-at-point
              omnigent-automation-from-session)))
    (should (equal (mapcar #'cdr (car case)) (cddr case)))
    (cl-letf (((symbol-function 'transient-setup)
               (lambda (_prefix _layout _edit &rest args)
                 (should
                  (equal
                   (mapcar
                    #'car (car (plist-get args :scope)))
                   (cadr case))))))
      (omnigent--choose-row-action nil nil (car case)))))

(ert-deftest omnigent-session-pr-action-keys ()
  "Offer fixed keys only for PR changes allowed by the workspace."
  (should
   (equal
    (mapcar #'cdr omnigent-session-pr-actions)
    '(omnigent-session-pull-request-diff
      omnigent-session-pr-commit-diff
      omnigent-session-unlink-pr
      omnigent-session-pr-compare
      :merge
      :enqueue
      :dequeue
      :close
      :reopen
      :draft
      :ready)))
  (let ((row '("session" . "url")))
    (cl-letf (((symbol-function 'omnigent-session--row-key)
               (lambda () row)))
      (dolist (case
               '((nil)
                 ((:merge :close :draft) "m" "c" "t")
                 ((:enqueue :close :draft) "m" "c" "t")
                 ((:dequeue :close :draft) "M" "c" "t")
                 ((:close :ready) "c" "R")
                 ((:reopen) "r")))
        (let (columns)
          (cl-letf (((symbol-function 'omnigent--pr-menu)
                     (lambda (_row callback)
                       (funcall callback (car case) "sha")))
                    ((symbol-function 'transient-setup)
                     (lambda (_prefix _layout _edit &rest args)
                       (setq columns (plist-get args :scope)))))
            (with-current-buffer (window-buffer (selected-window))
              (omnigent-session-action-at-point)))
          (should
           (equal (mapcar #'car (car columns)) '("d" "D" "u" "s")))
          (should
           (equal (mapcar #'car (cdr columns)) (cdr case))))))))

(ert-deftest omnigent-session-action-letter-keys ()
  "Keep keys unique and prefix-free for large custom menus."
  (cl-letf (((symbol-function 'transient-setup)
             (lambda (_prefix _layout _edit &rest args)
               (let ((keys
                      (mapcar #'car (car (plist-get args :scope)))))
                 (should (equal (car keys) "a a"))
                 (should (equal (car (last keys)) "b a"))
                 (should (= 26 (length (delete-dups keys))))))))
    (omnigent--choose-row-action
     nil nil
     (make-list 26 '("Action" . ignore)))))

(ert-deftest omnigent-conversation-session-actions ()
  "Target the conversation even on a link and reject a changed session."
  (with-temp-buffer
    (let ((omnigent-conversation--session-id "source"))
      (omnigent-conversation-mode))
    (goto-char (point-min))
    (let ((inhibit-read-only t))
      (insert (propertize "link" 'omnigent-session-id "other")))
    (goto-char (point-min))
    (let ((omnigent-session-actions '(("Custom" . forward-char)))
          suffix)
      (cl-letf (((symbol-function 'transient-setup)
                 (lambda (prefix _layout _edit &rest args)
                   (should (eq prefix 'omnigent--row-menu))
                   (setq suffix
                         (nth 2 (caar (plist-get args :scope)))))))
        (should
         (eq
          (key-binding (kbd "C-c C-x"))
          'omnigent-session-action-at-point))
        (omnigent-session-action-at-point)
        (should
         (equal (omnigent-session--session-id-at-point) "source"))
        (call-interactively suffix)
        (should (= (point) (1+ (point-min))))
        (setq-local omnigent-conversation-session-id "changed")
        (should-error
         (call-interactively suffix)
         :type 'user-error)))))

(ert-deftest omnigent-session-action-selects-row ()
  "Offer only commands for the current row and reject changed targets."
  (with-temp-buffer
    (insert "row")
    (let ((omnigent-session-pr-actions
           '(("Custom" . beginning-of-line)))
          (omnigent-session-actions '(("Session" . end-of-line)))
          (omnigent-session-project-actions
           '(("Project" . end-of-line)))
          changed)
      (cl-letf (((symbol-function 'transient-setup)
                 (lambda (prefix _layout _edit &rest args)
                   (should (eq prefix 'omnigent--row-menu))
                   (should
                    (equal (caar (car (plist-get args :scope))) "a"))
                   (when changed
                     (erase-buffer))
                   (call-interactively
                    (nth 2 (car (car (plist-get args :scope))))))))
        (put-text-property 1 4 'omnigent-session-id "s")
        (goto-char 1)
        (omnigent-session-action-at-point)
        (should (eobp))
        (put-text-property
         1 4 'omnigent-session-resource '("s" . "url"))
        (omnigent-session-action-at-point)
        (should (bobp))
        (set-text-properties 1 4 '(omnigent-session-project "p"))
        (omnigent-session-action-at-point)
        (should (eobp))
        (setq changed t)
        (should-error
         (omnigent-session-action-at-point)
         :type 'user-error)
        (should-error
         (omnigent-session-action-at-point)
         :type 'user-error)))))

(ert-deftest omnigent-refresh-all-connections-restarts-live-updates ()
  "Restart session updates and reconnect each open session."
  (let ((omnigent-sessions-updates 'old-updates)
        (first (generate-new-buffer " *omnigent-refresh-first*"))
        (second (generate-new-buffer " *omnigent-refresh-second*"))
        (draft (generate-new-buffer " *omnigent-refresh-draft*"))
        calls)
    (unwind-protect
        (progn
          (with-current-buffer first
            (setq-local omnigent-conversation-session-id "first"))
          (with-current-buffer second
            (setq-local omnigent-conversation-session-id "second"))
          (let ((omnigent-sessions--buffers
                 (list (cons "first" first) (cons "second" second))))
            (cl-letf (((symbol-function
                        'omnigent-transport-stop-session-updates)
                       (lambda (updates) (push updates calls)))
                      ((symbol-function 'omnigent-sessions-start)
                       (lambda () (push 'start calls)))
                      ((symbol-function
                        'omnigent-conversation-reconnect)
                       (lambda () (push (current-buffer) calls))))
              (with-current-buffer draft
                (call-interactively
                 #'omnigent-refresh-all-connections)
                (should (eq (current-buffer) draft)))))
          (should
           (equal
            (reverse calls) (list 'old-updates 'start first second))))
      (mapc #'kill-buffer (list first second draft)))))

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

(ert-deftest omnigent-disconnect-closes-conversation-windows ()
  "Close both views of a conversation and keep the unrelated window."
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (let* ((omnigent-sessions--buffers
              (list (cons "session" (current-buffer))))
             (original (selected-window))
             (first (split-window-below))
             (second (split-window first nil 'right)))
        (set-window-buffer first (current-buffer))
        (set-window-buffer second (current-buffer))
        (cl-letf (((symbol-function 'omnigent--stop-remote-hosts)
                   #'ignore))
          (omnigent-disconnect))
        (should (window-live-p original))
        (should-not (window-live-p first))
        (should-not (window-live-p second))))))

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
      (omnigent-connect omnigent-server-url)
      (should (string-suffix-p "visibility=mine" (caar requests)))
      (should-not omnigent-sessions)
      (funcall (cdr (nth 1 requests))
               200
               '((data . [((id . "stale"))])))
      (should-not omnigent-sessions)
      (funcall (cdar requests) 200 '((data . [((id . "fresh"))])))
      (should
       (equal (alist-get 'id (car omnigent-sessions)) "fresh")))))

(ert-deftest omnigent-list-sessions-requests-most-recent ()
  "Request the most recently updated sessions owned by the current account."
  (let ((omnigent-transport-session-limit 42))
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
  "Apply owned visibility to project-scoped requests."
  (let ((omnigent-transport-session-limit 20))
    (cl-letf
        (((symbol-function 'omnigent-transport--request)
          (lambda (_session-id method path callback &optional _data)
            (should (equal method "GET"))
            (should
             (equal
              path
              "/v1/sessions?limit=20&sort_by=updated_at&order=desc&expand_families=true&visibility=mine&project=Side%20Work"))
            (should (eq callback #'ignore)))))
      (omnigent-transport-list-sessions #'ignore "Side Work"))))

(ert-deftest omnigent-archived-search-refreshes-current-query-only ()
  "Ignore late replies and show transcript matches in the same picker."
  (let ((minibuffer-setup-hook nil)
        requests
        refreshed)
    (should
     (eq
      (lookup-key omnigent-session-mode-map (kbd "A"))
      #'omnigent-session-search-archived))
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_delay _repeat fn &rest args)
                 (apply fn args)
                 nil))
              ((symbol-function 'omnigent-transport-search-archived)
               (lambda (_query _after callback)
                 (push callback requests)))
              ((symbol-function 'omnigent--path-minibuffer-refresh)
               (lambda (_) (setq refreshed (1+ (or refreshed 0)))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (with-temp-buffer
                   (setq-local post-command-hook nil)
                   (run-hooks 'minibuffer-setup-hook)
                   (insert "first")
                   (run-hooks 'post-command-hook)
                   (erase-buffer)
                   (insert "needle")
                   (run-hooks 'post-command-hook)
                   (funcall (car requests)
                            200
                            '((data
                               .
                               [((id . "new")
                                 (archived . t)
                                 (title . "Review")
                                 (search_snippet . "needle"))])))
                   (funcall (cadr requests) 200 '((data . [])))
                   (should
                    (equal
                     (all-completions "needle" table)
                     '("Review [new]  needle")))
                   "Review [new]  needle"))))
      (should
       (equal
        (alist-get 'id (omnigent--read-archived-session)) "new"))
      (should (= refreshed 1)))))

(ert-deftest omnigent-archived-search-pages-by-message ()
  "Keep server matches beyond the first page and exclude active sessions."
  (let (requests
        results)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method path callback &rest _)
                 (should (equal method "GET"))
                 (should (string-match-p "visibility=archived" path))
                 (should (string-match-p "search_query=a%26b" path))
                 (push (cons path callback) requests))))
      (omnigent-sessions-search-archived
       "a&b" #'always
       (lambda (rows) (setq results rows)))
      (funcall (cdar requests)
               200
               '((data . [((id . "active"))])
                 (has_more . t)
                 (last_id . "x y")))
      (should (string-suffix-p "&after=x%20y" (caar requests)))
      (funcall (cdar requests)
               200
               '((data
                  .
                  [((id . "old")
                    (title . "Review")
                    (archived . t)
                    (search_snippet . "a&b"))])))
      (should
       (equal
        (mapcar
         (lambda (row) (alist-get 'id row)) results)
        '("old"))))))

(ert-deftest omnigent-archived-search-lists-recent-without-query ()
  "Request the 10 most recent archived sessions without paging."
  (let (requests
        results)
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (_method path callback &rest _)
                 (push (cons path callback) requests))))
      (omnigent-sessions-search-archived
       "" #'always
       (lambda (rows) (setq results rows)))
      (should (string-match-p "visibility=archived" (caar requests)))
      (should (string-match-p "&limit=10" (caar requests)))
      (should-not (string-match-p "search_query" (caar requests)))
      (funcall (cdar requests)
               200
               '((data . [((id . "old") (archived . t))])
                 (has_more . t)
                 (last_id . "old")))
      (should (= 1 (length requests)))
      (should
       (equal
        (mapcar
         (lambda (row) (alist-get 'id row)) results)
        '("old"))))))

(ert-deftest omnigent-archived-search-confirms-before-opening ()
  "Only open the selected session after a confirmed successful restore."
  (let (confirm
        response
        opened)
    (cl-letf (((symbol-function 'omnigent--read-archived-session)
               (lambda () '((id . "old") (title . "Review"))))
              ((symbol-function 'y-or-n-p) (lambda (&rest _) confirm))
              ((symbol-function 'omnigent-sessions--write-archive)
               (lambda (id archived callback)
                 (should (equal id "old"))
                 (should-not archived)
                 (setq response callback)))
              ((symbol-function 'omnigent-session-refresh) #'ignore)
              ((symbol-function 'omnigent--open)
               (lambda (&rest args) (setq opened args))))
      (omnigent-session-search-archived)
      (should-not response)
      (setq confirm t)
      (omnigent-session-search-archived)
      (should-not opened)
      (funcall response 200 nil nil)
      (should (equal opened '("old" "Review"))))))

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

(ert-deftest omnigent-workspace-find-file-browses-and-opens ()
  "List the root and selected directory before opening the selected file."
  (let ((omnigent--file-search-support nil)
        (choices '("src/" "file.txt"))
        directories
        opened)
    (cl-letf (((symbol-function 'omnigent-workspace-find-paths)
               (lambda (_id _query callback)
                 (funcall callback 404 nil)))
              ((symbol-function 'omnigent-workspace-list-directory)
               (lambda (id path callback)
                 (push (list id path) directories)
                 (funcall callback
                          200
                          (if (string-empty-p path)
                              '(((name . "src") (type . "directory")))
                            '(((name . "file.txt")
                               (type . "file")))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt candidates &rest _)
                 (let ((choice (pop choices)))
                   (should (member choice candidates))
                   choice)))
              ((symbol-function 'omnigent--workspace-open-file)
               (lambda (&rest args) (setq opened args))))
      (omnigent-workspace-find-file "session"))
    (should
     (equal
      (nreverse directories) '(("session" "") ("session" "src"))))
    (should (equal opened '("session" "src/file.txt")))))

(provide 'omnigent-test)

(ert-deftest omnigent-host-login-retries-after-interactive-login ()
  "Run the CLI in a terminal and retry only after login succeeds."
  (let ((omnigent-executable "/bin/omnigent")
        (omnigent-transport--generation 42)
        (url "https://server.example")
        (terminal (generate-new-buffer " *test login terminal*"))
        exit-status
        sentinel
        retry)
    (unwind-protect
        (with-temp-buffer
          (let ((registration (current-buffer)))
            (cl-letf (((symbol-function 'executable-find) #'identity)
                      ((symbol-function 'make-term)
                       (lambda (_name
                                program startfile &rest arguments)
                         (should (equal program "/bin/omnigent"))
                         (should-not startfile)
                         (should
                          (equal arguments (list "login" "--" url)))
                         terminal))
                      ((symbol-function 'get-buffer-process)
                       (lambda (buffer)
                         (should (eq buffer terminal))
                         'login))
                      ((symbol-function 'process-sentinel) #'ignore)
                      ((symbol-function 'set-process-sentinel)
                       (lambda (_process callback)
                         (setq sentinel callback)))
                      ((symbol-function 'process-status)
                       (lambda (_) 'exit))
                      ((symbol-function 'process-exit-status)
                       (lambda (_) exit-status))
                      ((symbol-function 'term-char-mode)
                       (lambda ()
                         (should (eq (current-buffer) terminal))))
                      ((symbol-function 'pop-to-buffer)
                       (lambda (&rest _)
                         (ert-fail
                          "Login terminal should stay hidden")))
                      ((symbol-function 'run-at-time)
                       (lambda (_delay
                                _repeat
                                callback
                                process
                                generation
                                field
                                _deadline)
                         (should
                          (eq callback #'omnigent--host-login-prompt))
                         (should (eq process 'login))
                         (should (= generation 42))
                         (should (eq field 'username))))
                      ((symbol-function 'omnigent--launch-host)
                       (lambda (_name server buffer callback)
                         (should (equal server url))
                         (should (eq buffer registration))
                         (should
                          (eq
                           callback
                           #'omnigent--register-host-sentinel))
                         (setq retry t))))
              (should
               (omnigent--register-host-login url registration 42))
              (setq exit-status 1)
              (funcall sentinel 'login "failed")
              (should-not retry)
              (setq exit-status 0)
              (funcall sentinel 'login "finished")
              (should retry))))
      (kill-buffer terminal))))

(ert-deftest omnigent-host-login-reads-credentials-from-minibuffer ()
  "Send each minibuffer response only after the corresponding CLI prompt."
  (let ((omnigent-username "operator")
        (omnigent-transport--generation 42)
        sent)
    (with-temp-buffer
      (let ((terminal (current-buffer)))
        (cl-letf (((symbol-function 'process-buffer)
                   (lambda (_) terminal))
                  ((symbol-function 'process-live-p) (lambda (_) t))
                  ((symbol-function 'active-minibuffer-window)
                   #'ignore)
                  ((symbol-function 'run-at-time) #'ignore)
                  ((symbol-function 'read-string)
                   (lambda (_prompt initial)
                     (should (equal initial "operator"))
                     "operator"))
                  ((symbol-function 'read-passwd)
                   (lambda (_) "example password"))
                  ((symbol-function 'process-send-string)
                   (lambda (_process input) (push input sent)))
                  ((symbol-function 'pop-to-buffer)
                   (lambda (&rest _)
                     (ert-fail
                      "Recognized prompts should stay hidden"))))
          (insert "Username [admin]: ")
          (omnigent--host-login-prompt
           'login 42 'username (+ (float-time) 12))
          (omnigent--host-login-prompt
           'login 42 'password (+ (float-time) 12))
          (should (equal sent '("operator\n")))
          (insert "operator\nPassword: ")
          (omnigent--host-login-prompt
           'login 42 'password (+ (float-time) 12))
          (should
           (equal sent '("example password\n" "operator\n"))))))))

;;; omnigent-test.el ends here

(ert-deftest omnigent-workspace-search-ignores-obsolete-responses ()
  "Keep only matches for the latest input while the prompt is active."
  (let (requests
        candidates)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat function &rest args)
                 (apply function args)
                 nil))
              ((symbol-function 'omnigent-workspace-search)
               (lambda (_session query callback)
                 (push (cons query callback) requests))))
      (let ((source
             (omnigent--workspace-search-source
              "session"
              (lambda (action)
                (cond
                 ((eq action 'flush)
                  (setq candidates nil))
                 ((consp action)
                  (setq candidates action)))))))
        (funcall source "old")
        (funcall source "new")
        (funcall (alist-get "new" requests nil nil #'equal)
                 200
                 '((matches
                    .
                    [((path . "src/a: b")
                      (line . 12)
                      (text . "new match"))])))
        (funcall (alist-get "old" requests nil nil #'equal)
                 200
                 '((matches
                    .
                    [((path . "old")
                      (line . 1)
                      (text . "obsolete"))])))
        (should (equal candidates '("src/a: b:12: new match")))
        (should
         (equal
          (get-text-property 0 'omnigent-match
                             (car candidates))
          '("src/a: b" . 12)))
        (funcall source 'destroy)
        (funcall (alist-get "new" requests nil nil #'equal)
                 200
                 '((matches
                    .
                    [((path . "old")
                      (line . 1)
                      (text . "obsolete"))])))
        (should (equal candidates '("src/a: b:12: new match")))))))

(ert-deftest
    omnigent-session-search-opens-the-selected-duplicate-title
    ()
  "Show project and parent context and open the selected session by ID."
  (let ((omnigent-sessions
         '(((id . "parent") (title . "API launch") (project_id . "p"))
           ((id . "root") (title . "Review"))))
        (omnigent-sessions-projects '(((id . "p") (name . "Atlas"))))
        (omnigent-sessions--project-catalog nil)
        (omnigent-sessions--project-lists
         (make-hash-table :test 'equal))
        (omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-completion-frontend nil)
        opened)
    (puthash
     "parent"
     '(((id . "child")
        (title . "Review")
        (parent_session_id . "parent")))
     omnigent-sessions--children)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (let* ((matches (all-completions "Review" table))
                        (metadata (completion-metadata "" table nil))
                        (annotate
                         (completion-metadata-get
                          metadata 'annotation-function)))
                   (should (= 2 (length matches)))
                   (or (seq-find
                        (lambda (match)
                          (equal
                           (funcall annotate match)
                           "  Atlas › API launch"))
                        matches)
                       (ert-fail "Missing child context")))))
              ((symbol-function 'omnigent--open)
               (lambda (id title) (setq opened (list id title)))))
      (omnigent-session-search)
      (should (equal opened '("child" "Review"))))))

(ert-deftest omnigent-rewind-keeps-fork-attachments-in-message-content
    ()
  "Send a fork-owned attachment reference with the edited rewind prompt."
  (let* ((attachment
          '((type . "input_image")
            (file_id . "file_fork")
            (filename . "diagram.png")))
         (event
          (omnigent-transport--user-message-event
           "Edited prompt" nil (list attachment)))
         (content
          (alist-get
           "content" (alist-get "data" event nil nil #'equal)
           nil nil #'equal)))
    (should
     (equal
      (aref content 0)
      '(("type" . "input_text") ("text" . "Edited prompt"))))
    (should (equal (aref content 1) attachment))))

(ert-deftest omnigent-rewind-opens-fork-before-archiving-source ()
  "Discard an edited draft and archive descendants before the original."
  (let ((source (generate-new-buffer " *rewind source*"))
        (target (generate-new-buffer " *rewind target*"))
        (omnigent-sessions '(((id . "conv_source"))))
        (omnigent-sessions--rewinding nil)
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        archived
        refreshed)
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer source)
          (insert "Edited during rewind")
          (add-hook 'kill-buffer-hook
                    (lambda () (should (equal (buffer-string) "")))
                    nil
                    t)
          (setq-local omnigent-conversation--prompt-start
                      (copy-marker (point-min)))
          (with-current-buffer target
            (setq-local omnigent-conversation--prompt-start
                        (copy-marker (point-min))))
          (cl-letf
              (((symbol-function 'omnigent--conversation-buffer)
                (lambda (id title)
                  (should (equal id "conv_fork"))
                  (should (equal title "Original name"))
                  target))
               ((symbol-function 'omnigent-transport--request)
                (lambda (id method path callback &rest args)
                  (should (eq (window-buffer) target))
                  (cond
                   ((equal method "GET")
                    (funcall
                     callback
                     200
                     `((data
                        .
                        ,(pcase path
                           ("/v1/sessions/conv_source/child_sessions"
                            [((id . "child"))])
                           ("/v1/sessions/child/child_sessions"
                            [((id . "grandchild"))])
                           ("/v1/sessions/conv_source/side_chats"
                            [((id . "side"))])
                           (_ [])))
                       (has_more . :json-false))))
                   (t
                    (should (equal method "PATCH"))
                    (push id archived)
                    (if (equal id "conv_source")
                        (progn
                          (should
                           (equal
                            args
                            '((("title" . "[rewined] Original name")
                               ("archived" . t)))))
                          (should
                           (member id omnigent-sessions--rewinding))
                          (omnigent-sessions--refresh-children
                           id source)
                          (should-not
                           (gethash
                            id omnigent-sessions--child-requests)))
                      (should (equal args '((("archived" . t))))))
                    (funcall callback 200 nil)))))
               ((symbol-function 'omnigent-session-refresh)
                (lambda () (setq refreshed t))))
            (omnigent--conversation-rewind-result
             source
             (selected-window)
             "conv_source"
             "Original name"
             200
             '((session_id . "conv_fork")
               (prompt . "Earlier prompt")
               (attachments
                .
                [((type . "input_file")
                  (file_id . "file_fork")
                  (filename . "brief.pdf"))]))))
          (should (eq (window-buffer) target))
          (should-not (buffer-live-p source))
          (should (equal (car archived) "conv_source"))
          (should
           (member "grandchild" (cdr (member "child" archived))))
          (should (member "side" archived))
          (should (= (length archived) 4))
          (should (alist-get 'archived (car omnigent-sessions)))
          (should-not (omnigent-sessions-row "conv_source"))
          (should-not omnigent-sessions--rewinding)
          (should refreshed)
          (with-current-buffer target
            (should
             (string-prefix-p "Earlier prompt" (buffer-string)))
            (should
             (equal
              (alist-get
               'file_id (car (omnigent--attachment-paths)))
              "file_fork"))))
      (when (buffer-live-p source)
        (kill-buffer source))
      (when (buffer-live-p target)
        (kill-buffer target)))))

(ert-deftest omnigent-rewind-unsupported-harness-preserves-draft ()
  "Reject a rewind in a Codex session before any network request."
  (with-temp-buffer
    (insert "/rewind")
    (setq-local omnigent-conversation-header-data
                '((harness . "codex-native")))
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (&rest _) (ert-fail "Unexpected request"))))
      (should-error
       (omnigent--conversation-dispatch "/rewind")
       :type 'user-error)
      (should (equal (buffer-string) "/rewind")))))


(ert-deftest omnigent-rewind-missing-child-stops-queued-refresh ()
  "Discard a deleted child and skip its queued refresh."
  (let ((omnigent-sessions--children (make-hash-table :test 'equal))
        (omnigent-sessions--child-requests
         (make-hash-table :test 'equal))
        callbacks
        errors)
    (puthash "source" '(((id . "child"))) omnigent-sessions--children)
    (cl-letf (((symbol-function
                'omnigent-transport-list-child-sessions)
               (lambda (_id callback &rest _)
                 (push callback callbacks)))
              ((symbol-function 'omnigent-sessions--error)
               (lambda (&rest args) (push args errors))))
      (dotimes (_ 2)
        (omnigent-sessions--refresh-children "child" nil))
      (funcall (pop callbacks)
               404
               '((error
                  .
                  ((code . "not_found")
                   (message . "Session not found")))))
      (should-not errors)
      (should-not callbacks)
      (should-not (omnigent-sessions-children "source")))))

(ert-deftest omnigent-rewind-archive-failure-keeps-source ()
  "Show the original again if the server refuses to archive it."
  (with-temp-buffer
    (let ((omnigent-sessions--rewinding (list "source"))
          (source (current-buffer)))
      (cl-letf (((symbol-function 'omnigent-transport--request)
                 (lambda (_id _method _path callback &rest _)
                   (funcall callback 403 nil)))
                ((symbol-function 'omnigent-session-refresh)
                 #'ignore))
        (omnigent--conversation-rewind-archive-source
         source "source" "Original")
        (should (buffer-live-p source))
        (should-not omnigent-sessions--rewinding)))))

(ert-deftest omnigent-file-search-probes-once-per-host ()
  "Share an unsupported probe across sessions until the connection changes."
  (let ((omnigent--file-search-support nil)
        (omnigent-transport--generation 10)
        (requests 0)
        results)
    (cl-letf (((symbol-function 'omnigent-sessions-row)
               (lambda (id)
                 `((host_id
                    .
                    ,(if (equal id "other")
                         "b"
                       "a")))))
              ((symbol-function 'omnigent-workspace-find-paths)
               (lambda (_id _query callback)
                 (cl-incf requests)
                 (funcall callback 501 '((code . "unimplemented"))))))
      (dolist (id '("one" "two" "other"))
        (omnigent--file-search
         id ""
         (lambda (status _body) (push status results))))
      (should (equal results '(unsupported unsupported unsupported)))
      (should (= requests 2))
      (cl-incf omnigent-transport--generation)
      (omnigent--file-search "one" "" #'ignore)
      (should (= requests 3)))))

(ert-deftest omnigent-file-search-retries-transient-errors ()
  "Do not downgrade the host on permission or network errors."
  (let ((omnigent--file-search-support nil)
        (statuses '(403 503 nil))
        results)
    (cl-letf (((symbol-function 'omnigent-workspace-find-paths)
               (lambda (_id _query callback)
                 (funcall callback (pop statuses) "error"))))
      (dotimes (_ 3)
        (omnigent--file-search
         "session" ""
         (lambda (status _body) (push status results))))
      (should (equal results '(nil 503 403))))))

(ert-deftest omnigent-file-search-scopes-and-preserves-ranking ()
  "Send the selected directory and return workspace-relative results in order."
  (cl-letf (((symbol-function 'omnigent-transport--request)
             (lambda (id method path callback data)
               (should (equal id "session"))
               (should (equal method "POST"))
               (should (string-suffix-p "/SearchFiles" path))
               (should (equal (alist-get 'path data) "src/lib"))
               (should (equal (alist-get 'query data) "mn"))
               (should
                (equal
                 (alist-get 'mode data) "FILE_SEARCH_MODE_FUZZY"))
               (funcall callback
                        200
                        '((results
                           .
                           [((entry . ((path . "z/main.el"))))
                            ((entry . ((path . "another.el"))))]))))))
    (omnigent-workspace-find-paths
     "session" "src/lib/mn"
     (lambda (status paths)
       (should (equal status 200))
       (should
        (equal paths '("src/lib/z/main.el" "src/lib/another.el")))))))

(ert-deftest omnigent-file-search-refreshes-only-current-query ()
  "Keep cached matches while typing and ignore late and canceled requests."
  (with-temp-buffer
    (let (requests
          timers
          refreshes)
      (cl-letf (((symbol-function 'omnigent--file-search)
                 (lambda (_id query cb)
                   (push (cons query cb) requests)))
                ((symbol-function 'run-at-time)
                 (lambda (delay _repeat fn)
                   (should (= delay omnigent-workspace-search-delay))
                   (push fn timers)
                   fn))
                ((symbol-function 'cancel-timer) #'ignore))
        (let ((refresh (lambda (status) (push status refreshes))))
          (omnigent--path-update "id" "" refresh)
          (funcall (cdar requests) 200 '("src/init.el"))
          (omnigent--path-update "id" "m" refresh)
          (omnigent--path-update "id" "ma" refresh)
          (should (equal omnigent--path-results '("src/init.el")))
          (mapc #'funcall timers)
          (should (equal (mapcar #'car requests) '("ma" "")))
          (omnigent--path-update "id" "mn" refresh)
          (funcall (car timers))
          (funcall (cdar requests) 200 '("src/main.el"))
          (funcall (cdr (cadr requests)) 200 '("old.el"))
          (should (equal refreshes '(200 200)))
          (should
           (equal omnigent--path-results '("src/main.el"))))))))

(ert-deftest omnigent-file-search-mention-keeps-nonprefix-matches ()
  "Offer server-ranked files through the composer without prefix matching."
  (with-temp-buffer
    (let ((omnigent--file-search-support nil)
          (omnigent-conversation-session-id "session")
          (omnigent--file-completion-cache
           (make-hash-table :test 'equal))
          (omnigent-completion-frontend nil))
      (omnigent--path-setup)
      (cl-letf (((symbol-function
                  'omnigent--session-mention-candidates)
                 #'ignore)
                ((symbol-function 'omnigent-workspace-find-paths)
                 (lambda (_id query callback)
                   (should (equal query "mn"))
                   (funcall callback
                            200
                            '("z/main.el" "a/menu.el")))))
        (should
         (equal
          (completion-all-completions
           "@mn" #'omnigent--file-candidates nil 3)
          '("@z/main.el" "@a/menu.el" . 0)))))))

(ert-deftest omnigent-file-search-opens-ranked-preview ()
  "Pass the chosen workspace path to the existing preview without directory reads."
  (let ((omnigent--file-search-support nil)
        opened)
    (cl-letf (((symbol-function 'omnigent-workspace-find-paths)
               (lambda (_id query callback)
                 (should (equal query ""))
                 (funcall callback 200 '("lib/item.el"))))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (with-temp-buffer
                   (run-hooks 'minibuffer-setup-hook)
                   (car (all-completions "itm" table)))))
              ((symbol-function 'omnigent--workspace-open-file)
               (lambda (id path) (setq opened (list id path)))))
      (let ((minibuffer-setup-hook nil))
        (omnigent-workspace-find-file "session")))
    (should (equal opened '("session" "lib/item.el")))))

(defvar corfu-quit-no-match)
(defvar corfu-on-exact-match)

(ert-deftest omnigent-file-search-corfu-keeps-mentions-active ()
  "Keep Corfu active for asynchronous mentions without changing other tables."
  (require 'omnigent-corfu)
  (let ((completion-in-region--data
         (list 1 2 #'omnigent--file-candidates))
        (corfu-quit-no-match t)
        (corfu-on-exact-match 'quit))
    (omnigent-corfu--exhibit
     (lambda (auto)
       (should auto)
       (should-not corfu-quit-no-match)
       (should (eq corfu-on-exact-match 'show)))
     t)
    (setq completion-in-region--data (list 1 2 #'ignore))
    (omnigent-corfu--exhibit
     (lambda (_auto)
       (should corfu-quit-no-match)
       (should (eq corfu-on-exact-match 'quit))))))

(ert-deftest omnigent-workspace-review-worktrees ()
  "Offer only nested worktrees and cancel without requesting a diff."
  (let (rows
        answer
        result)
    (cl-letf (((symbol-function 'omnigent-sessions-row)
               (lambda (_id)
                 '((host_id . "host") (workspace . "/project"))))
              ((symbol-function 'omnigent-transport-request)
               (lambda (_method _url callback)
                 (funcall callback 200 `((data . ,rows)))))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices &rest _)
                 (should (equal choices '("." "trees/topic")))
                 (or answer (signal 'quit nil)))))
      (let ((done (lambda (repo) (push repo result))))
        (setq rows
              [((path . "/project"))
               ((path . "/project-other"))
               ((path . "/project/../outside"))])
        (omnigent--workspace-review-repository "s" done)
        (should (equal result '(nil)))
        (setq rows (vconcat rows [((path . "/project/trees/topic"))]))
        (omnigent--workspace-review-repository "s" done)
        (should (equal result '(nil)))
        (setq answer "trees/topic")
        (omnigent--workspace-review-repository "s" done)
        (should (equal result '("trees/topic" nil)))))))
