;;; omnigent-workflows-test.el --- Workflow tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-workflow-menu-bindings ()
  "Bind contextual menus, direct refresh and section navigation."
  (let ((list-map omnigent-workflow-list-mode-map)
        (detail-map omnigent-workflow-detail-mode-map))
    (should
     (eq (keymap-lookup list-map "?") #'omnigent-workflow-menu))
    (should
     (eq (keymap-lookup list-map "RET") #'omnigent-workflow-view))
    (should
     (eq (keymap-lookup list-map "g") #'omnigent-workflow-refresh))
    (should
     (eq
      (keymap-lookup detail-map "?")
      #'omnigent-workflow-section-menu))
    (should
     (eq (keymap-lookup detail-map "RET") #'omnigent-workflow-edit))
    (should
     (eq (keymap-lookup detail-map "q") #'kill-buffer-and-window))
    (should
     (eq
      (keymap-lookup detail-map "g") #'omnigent-workflow-refresh))))

(ert-deftest omnigent-workflow-step-draft ()
  "Stage changes, restore the moved step and highlight only that section."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (omnigent-workflow-detail-mode)
      (let ((item
             '((steps
                .
                [((id . "step-1")
                  (name . "First")
                  (goal . "Old")
                  (depends_on . []))
                 ((id . "step-3")
                  (name . "Second")
                  (goal . "Next"))]))))
        (omnigent-workflow--render item)
        (should (looking-at-p "▼ Introduction"))
        (omnigent-workflow-toggle)
        (should (looking-at-p "▶ Introduction"))
        (should (invisible-p (line-end-position)))
        (omnigent-workflow-toggle)
        (should (looking-at-p "▼ Introduction"))
        (should-not (invisible-p (line-end-position)))
        (outline-next-visible-heading 1)
        (should (equal "step-1" (omnigent-workflow--section)))
        (omnigent-workflow-edit)
        (cl-letf (((symbol-function 'read-number)
                   (lambda (&rest _) 2))
                  ((symbol-function 'completing-read-multiple)
                   (lambda (&rest _) '("step-3")))
                  ((symbol-function 'omnigent-workflow-settings)
                   #'ignore))
          (omnigent-workflow-step-position)
          (omnigent-workflow-step-dependencies))
        (erase-buffer)
        (insert "New")
        (omnigent-workflow-save)
        (set-buffer-modified-p nil)
        (should (equal "step-1" (omnigent-workflow--section)))
        (should
         (eq (overlay-get omnigent-workflow--highlight 'face)
             'omnigent-session-current))
        (should
         (= (point) (overlay-start omnigent-workflow--highlight)))
        (should
         (= (point-max) (overlay-end omnigent-workflow--highlight)))
        (let ((step
               (aref (alist-get 'steps omnigent-workflow--item) 1)))
          (should (equal (alist-get 'depends_on step) ["step-3"]))
          (should (equal (alist-get 'goal step) "New"))
          (should
           (equal
            (alist-get
             'goal (aref (alist-get 'steps item) 0))
            "Old")))
        (omnigent-workflow-add-before)
        (should
         (equal "step-4" (alist-get 'id omnigent-workflow--step)))
        (omnigent-workflow-cancel)))))

(ert-deftest omnigent-workflow-empty-introduction ()
  "Keep the introduction open when the description is empty or blank."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (omnigent-workflow-detail-mode)
      (omnigent-workflow--render '((steps . [])))
      (omnigent-workflow-edit)
      (dolist (text '("" "  \n"))
        (insert text)
        (should
         (string-match-p
          "nonempty description"
          (error-message-string
           (should-error
            (omnigent-workflow-save)
            :type 'user-error))))
        (should (equal text (buffer-string))))
      (set-buffer-modified-p nil)
      (omnigent-workflow-cancel))))

(ert-deftest omnigent-workflow-completion ()
  "Complete only workflow arguments and leave room for instructions."
  (with-temp-buffer
    (let ((omnigent-conversation--prompt-start (copy-marker (point)))
          (omnigent--conversation-command-skills
           '(("/workflow" . "Run")))
          (omnigent-workflow--cache nil))
      (insert "/workflow ")
      (setq omnigent-workflow--cache
            (cons
             (omnigent-workflow--account)
             '(((name . "Review code")
                (description . "Check changes")))))
      (should (= (point) (car (omnigent--workflow-capf))))
      (insert "Review")
      (let ((capf (omnigent--workflow-capf)))
        (should (equal '("Review code") (nth 2 capf)))
        (should
         (string-match-p
          "Check changes"
          (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                   "Review code")))
        (insert " code")
        (funcall (plist-get (nthcdr 3 capf) :exit-function)
                 "Review code"
                 'finished))
      (should (equal (buffer-string) "/workflow \"Review code\" "))
      (should-not (omnigent--workflow-capf)))))

(ert-deftest omnigent-workflow-start-input ()
  "Use one skill invocation and link the saved definition."
  (let* ((fields
          (omnigent-workflow--run-fields
           '((id . "abc") (name . "Review")) "Check API"))
         (input (alist-get 'initial_input fields))
         (data (alist-get 'data input)))
    (should (equal (alist-get 'workflow_id fields) "abc"))
    (should (equal (alist-get 'type input) "slash_command"))
    (should (equal (alist-get 'name data) "workflow"))
    (should
     (string-match-p
      "ID abc.*Check API" (alist-get 'arguments data)))))

(ert-deftest omnigent-workflow-completion-trigger ()
  "Show native completion without inserting a candidate or changing a later draft."
  (save-window-excursion
    (with-temp-buffer
      (switch-to-buffer (current-buffer))
      (let ((omnigent-conversation--prompt-start
             (copy-marker (point)))
            (omnigent--conversation-command-skills
             '(("/workflow" . "Run")))
            (last-command-event ?\s)
            callback
            shown)
        (cl-letf (((symbol-function 'omnigent-workflow--load)
                   (lambda (done) (setq callback done)))
                  ((symbol-function 'completion-help-at-point)
                   (lambda () (setq shown t))))
          (insert "/workflow ")
          (omnigent--workflow-trigger)
          (funcall callback '(((name . "Review"))))
          (should shown)
          (should (equal (buffer-string) "/workflow "))
          (setq shown nil)
          (insert "Something else")
          (funcall callback '(((name . "Review"))))
          (should-not shown))))))

(ert-deftest omnigent-workflow-sharing-pages ()
  "Follow empty shared pages and keep both roles for the same name."
  (with-temp-buffer
    (let ((omnigent-workflow--cache nil)
          (owned
           '((id . "mine")
             (name . "Review")
             (viewer_role . "owner")
             (shareable . t)))
          (shared
           '((id . "other")
             (name . "Review")
             (viewer_role . "viewer")
             (owner_display_name . "A")))
          result)
      (cl-letf (((symbol-function 'omnigent-transport-request)
                 (lambda (_method path done &optional _data)
                   (funcall done
                            200
                            (pcase path
                              ("/v1/info" '((workflow_sharing . t)))
                              ("/v1/workflows"
                               (list (cons 'data (vector owned))))
                              ("/v1/workflows/shared"
                               '((data . []) (next_cursor . "x/y")))
                              ("/v1/workflows/shared?after=x%2Fy"
                               (list (cons 'data (vector shared))))
                              (_ (ert-fail path)))))))
        (omnigent-workflow--load (lambda (items) (setq result items)))
        (should (equal result (list owned shared)))
        (let ((omnigent-conversation--prompt-start
               (copy-marker (point)))
              (omnigent--conversation-command-skills
               '(("/workflow" . "Run"))))
          (insert "/workflow ")
          (let* ((capf (omnigent--workflow-capf))
                 (candidate (cadr (nth 2 capf))))
            (should (equal "Review" (car (nth 2 capf))))
            (should (string-match-p "A" candidate))
            (insert candidate)
            (funcall (plist-get (nthcdr 3 capf) :exit-function)
                     candidate
                     'finished)
            (should
             (equal
              "/workflow \"Review\" (ID other) "
              (buffer-string)))))))))

(ert-deftest omnigent-workflow-sharing-access ()
  "Block viewer writes and hide grant actions for unshareable definitions."
  (with-temp-buffer
    (let ((omnigent-workflow--sharing t)
          (omnigent-workflow--item
           '((id . "other")
             (viewer_role . "viewer")
             (shareable . t))))
      (dolist (command
               '(omnigent-workflow-add-step
                 omnigent-workflow-delete
                 omnigent-workflow-share
                 omnigent-workflow-permissions
                 omnigent-workflow-revoke))
        (should-error (funcall command) :type 'user-error))
      (setq omnigent-workflow--item
            '((id . "mine")
              (viewer_role . "owner")
              (shareable . :json-false)))
      (should (omnigent-workflow--owned-p))
      (should-not (omnigent-workflow--shareable-p))
      (should-error (omnigent-workflow-share) :type 'user-error))))

(ert-deftest omnigent-workflow-sharing-unavailable ()
  "Keep owned entries when sharing is disabled or the shared request fails."
  (dolist (enabled '(nil t))
    (with-temp-buffer
      (let ((omnigent-workflow--cache nil)
            (owned '((id . "mine") (name . "Review")))
            shared-request
            results)
        (cl-letf (((symbol-function 'omnigent-transport-request)
                   (lambda (_method path done &optional _data)
                     (pcase path
                       ("/v1/info"
                        (funcall done
                                 200
                                 (list
                                  (cons 'workflow_sharing enabled))))
                       ("/v1/workflows"
                        (funcall done
                                 200
                                 (list (cons 'data (vector owned)))))
                       ("/v1/workflows/shared"
                        (setq shared-request t)
                        (funcall done 403 nil))
                       (_ (ert-fail path))))))
          (omnigent-workflow--load
           (lambda (items) (push items results)))
          (should (eq enabled shared-request))
          (should (equal results (list (list owned)))))))))
