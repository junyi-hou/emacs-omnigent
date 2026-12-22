;;; omnigent-integration-steps-test.el --- Unit tests for integration journey steps -*- lexical-binding: t; -*-

;;; Commentary:

;; Check the prompt and menu answers that integration journey steps use.

;;; Code:

(require 'ert)
(require 'omnigent-integration-steps)

(ert-deftest omnigent-integration-pr-action-waits-for-confirmation ()
  "Keep the menu answers active through a delayed PR confirmation."
  (let ((confirmed 'pending))
    (cl-labels
     ((confirm
       () (interactive)
       (run-at-time
        0 nil
        (lambda () (setq confirmed (y-or-n-p "Close PR? ")))))
      (show-menu
       ()
       (transient-setup
        'row-menu nil nil
        :scope (list nil (list "c" "Close" #'confirm)))))
     (cl-letf (((symbol-function 'omnigent-integration-goto-pr-row)
                #'ignore)
               ((symbol-function 'get-buffer-window)
                (lambda (&rest _) (selected-window)))
               ((symbol-function 'omnigent-integration-press)
                (lambda (_) (run-at-time 0 nil #'show-menu))))
       (omnigent-integration-pr-action
        "session" 44 "Close" '(("^Close " . nil)))
       (should-not confirmed)))))

(ert-deftest omnigent-integration-answering-file ()
  "Answer the upload prompt and reject an unexpected file prompt."
  (omnigent-integration-answering
   '(("^Upload file: " . "/tmp/diagram.png"))
   (should
    (equal (read-file-name "Upload file: ") "/tmp/diagram.png"))
   (should-error
    (read-file-name "Other file: ")
    :type 'ert-test-failed)))

(ert-deftest omnigent-integration-search-selects-server-result ()
  "Submit the matching candidate after the query triggers a search."
  (let ((minibuffer-setup-hook nil)
        (post-command-hook nil)
        results)
    (with-temp-buffer
      (cl-letf (((symbol-function 'completing-read-default)
                 (lambda (&rest _)
                   (run-hooks 'minibuffer-setup-hook)
                   (ert-fail
                    "The picker waited for keyboard input"))))
        (omnigent-integration-search
         (lambda ()
           "Simulate a picker that refreshes on input."
           (interactive)
           (add-hook 'post-command-hook
                     (lambda ()
                       (should (equal (buffer-string) "query"))
                       (setq results '("other" "result")))
                     nil t)
           (should
            (equal
             (completing-read
              "Find: "
              (lambda (str pred action)
                (complete-with-action action results str pred)))
             "result"))
           (should-not (y-or-n-p "Restore? ")))
         "Find: " "query" "result" '(("Restore" . nil)))))))

(ert-deftest omnigent-integration-mock-reply-selects-tools ()
  "Match Codex, delegation, and tool-free worker requests separately."
  (let ((run (omnigent-integration--make-run :mock-url "http://mock"))
        guards)
    (cl-letf (((symbol-function 'omnigent-integration--post-json)
               (lambda (_url body)
                 (push (alist-get 'required_tools body) guards))))
      (omnigent-integration-mock-reply
       run "Codex" '(((text . "Done"))))
      (omnigent-integration-mock-reply
       run "Delegate" '(((text . "Sent"))) ["sys_session_send"])
      (omnigent-integration-mock-reply
       run "Worker" '(((text . "Ready"))) [])
      (should
       (equal guards '([] ["sys_session_send"] ["exec_command"]))))))

(ert-deftest omnigent-integration-answering-replies-by-prompt ()
  "Answer each prompt kind from the answer that matches its text."
  (omnigent-integration-answering '(("\\`Name: " . "Ada")
                                    ("\\`Pick: " . "b")
                                    ("\\`Many: " . "x")
                                    ("\\`Sure\\? " . t))
    (should (equal "Ada" (read-string "Name: ")))
    (should (equal "b" (completing-read "Pick: " '("a" "b"))))
    (should (equal '("x") (completing-read-multiple "Many: " '("x"))))
    (should (eq t (y-or-n-p "Sure? ")))
    (should (eq t (yes-or-no-p "Sure? ")))))

(ert-deftest omnigent-integration-answering-calls-function-answers ()
  "Pass the prompt and its choices to a function answer."
  (omnigent-integration-answering `(("\\`Pick: " .
                                     ,(lambda (prompt choices)
                                        (should (equal "Pick: " prompt))
                                        (car (last choices)))))
    (should (equal "c" (completing-read "Pick: " '("a" "b" "c"))))))

(ert-deftest omnigent-integration-answering-fails-unexpected-prompts ()
  "Fail the test when a prompt has no matching answer."
  (let ((result
         (should-error
          (omnigent-integration-answering '(("\\`Name: " . "Ada"))
            (read-string "Password: "))
          :type 'ert-test-failed)))
    (should (member "Password: " (cadr result)))))

(ert-deftest omnigent-integration-answering-chooses-menu-items ()
  "Run the row menu suffix whose label the :menu answer names."
  (let (ran)
    (omnigent-integration-answering '((:menu . "Merge PR"))
      (transient-setup
       'omnigent--row-menu nil nil
       :scope
       (cons
        (list
         (list "o" "Open" (lambda () (interactive) (setq ran 'open))))
        (list
         (list "m" "Merge PR" (lambda () (interactive) (setq ran 'merge)))))))
    (should (eq ran 'merge))))

(ert-deftest omnigent-integration-answering-fails-missing-menu-items ()
  "Fail the test when the row menu does not offer the chosen item."
  (should-error
   (omnigent-integration-answering '((:menu . "Merge PR"))
     (transient-setup
      'omnigent--row-menu nil nil
      :scope (cons (list (list "o" "Open" #'ignore)) nil)))
   :type 'ert-test-failed))

(ert-deftest omnigent-integration-press-runs-bound-command ()
  "Run the command bound to the keys in the current buffer."
  (with-temp-buffer
    (let ((map (make-sparse-keymap))
          ran)
      (define-key map (kbd "C-c C-c") (lambda () (interactive) (setq ran t)))
      (use-local-map map)
      (omnigent-integration-press "C-c C-c")
      (should ran))))

(ert-deftest omnigent-integration-press-fails-unbound-keys ()
  "Fail the test when the keys have no command in the current buffer."
  (with-temp-buffer
    (use-local-map (make-sparse-keymap))
    (should-error (omnigent-integration-press "C-c C-z")
                  :type 'ert-test-failed)))

(defvar omnigent-integration-steps-test--pressed nil
  "Keys that the fixture menu ran, newest first.")

(defvar omnigent-integration-steps-test--locked nil
  "Non-nil when the fixture menu's locked suffix is inapt.")

(defun omnigent-integration-steps-test--first ()
  "Record the first fixture suffix."
  (interactive)
  (push "a" omnigent-integration-steps-test--pressed))

(defun omnigent-integration-steps-test--second ()
  "Record the second fixture suffix."
  (interactive)
  (push "b" omnigent-integration-steps-test--pressed))

(transient-define-prefix
 omnigent-integration-steps-test--menu
 ()
 "Fixture menu for menu key steps."
 ["Fixture"
  ("a" "First" omnigent-integration-steps-test--first)
  ("b" "Second" omnigent-integration-steps-test--second
   :inapt-if (lambda () omnigent-integration-steps-test--locked))])

(ert-deftest omnigent-integration-answering-presses-menu-keys ()
  "Press the listed keys, one each time the Transient menu opens."
  (let ((omnigent-integration-steps-test--pressed nil)
        (omnigent-integration-steps-test--locked nil))
    (omnigent-integration-answering
        '((omnigent-integration-steps-test--menu "b" "a"))
      (omnigent-integration-steps-test--menu)
      (omnigent-integration-steps-test--menu)
      (omnigent-integration-steps-test--menu))
    (should (equal '("a" "b") omnigent-integration-steps-test--pressed))))

(ert-deftest omnigent-integration-answering-fails-inapt-menu-keys ()
  "Fail the test when the listed key is inapt in the Transient menu."
  (let ((omnigent-integration-steps-test--locked t))
    (should-error
     (omnigent-integration-answering
         '((omnigent-integration-steps-test--menu "b"))
       (omnigent-integration-steps-test--menu))
     :type 'ert-test-failed)))

(ert-deftest omnigent-integration-answering-fails-unknown-menu-keys ()
  "Fail the test when the Transient menu has no listed key."
  (should-error
   (omnigent-integration-answering
       '((omnigent-integration-steps-test--menu "z"))
     (omnigent-integration-steps-test--menu))
   :type 'ert-test-failed))

;;; omnigent-integration-steps-test.el ends here
