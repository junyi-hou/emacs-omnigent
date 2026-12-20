;;; omnigent-integration-steps-test.el --- Unit tests for integration journey steps -*- lexical-binding: t; -*-

;;; Commentary:

;; Check the prompt and menu answers that integration journey steps use.

;;; Code:

(require 'ert)
(require 'omnigent-integration-steps)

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

;;; omnigent-integration-steps-test.el ends here
