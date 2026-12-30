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
         (input (aref (alist-get 'initial_items fields) 0))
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
        (cl-letf (((symbol-function 'omnigent-workflow--pages)
                   (lambda (_path done) (setq callback done)))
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
