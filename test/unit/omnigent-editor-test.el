;;; omnigent-editor-test.el --- Shared draft layout tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(defmacro omnigent-editor-test--with (busy &rest body)
  "Run BODY in a draft buffer whose save is in progress when BUSY is non-nil."
  (declare (indent 1))
  `(with-temp-buffer
     (let ((saving ,busy))
       (omnigent-editor-setup
        "note"
        (lambda () "Name  Test\n")
        (lambda () saving)
        #'save-buffer #'kill-buffer #'ignore)
       ,@body)))

(ert-deftest omnigent-editor-shared-bindings ()
  "Use the shared keys to run each editor's own commands."
  (dolist (entry '((omnigent-workflow-edit-mode workflow)
                   (omnigent-memory-detail-mode memory)
                   (omnigent-automation-edit-mode automation)))
    (with-temp-buffer
      (funcall (car entry))
      (should (derived-mode-p 'omnigent-edit-mode))
      (dolist (binding '(("C-c C-c" save) ("C-c C-k" cancel) ("C-c C-o" settings)))
        (let* ((action (cadr binding))
               (command (intern (format "omnigent-%s-%s" (cadr entry) action)))
               (key (kbd (car binding))))
          (cl-letf (((symbol-function command) (lambda () (interactive) action)))
            (should (eq (call-interactively (key-binding key)) action))))))))

(ert-deftest omnigent-editor-summary-above-text ()
  "Show the summary and rule above the text without inserting them."
  (omnigent-editor-test--with nil
    (insert "Body")
    (omnigent-editor-changed)
    (should (buffer-modified-p))
    (should (equal (buffer-string) "Body"))
    (should (equal (omnigent-editor-summary)
                   (concat "Name  Test\n" omnigent-editor-rule)))))

(ert-deftest omnigent-editor-discard ()
  "Ask before discarding changes and refuse while a save runs."
  (omnigent-editor-test--with nil
    (should (omnigent-editor--discard-p))
    (insert "Body")
    (let (asked)
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (setq asked prompt) nil)))
        (should-not (omnigent-editor--discard-p)))
      (should (equal asked "Discard note changes? "))))
  (omnigent-editor-test--with t
    (should-not (omnigent-editor--discard-p))))
