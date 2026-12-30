;;; omnigent-workflows-test.el --- Workflow tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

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
               '(omnigent-workflow-edit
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
