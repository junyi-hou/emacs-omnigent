;;; omnigent-diff-display-test.el --- Patch display tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent-diff)

(ert-deftest omnigent-diff-display-source ()
  "Show source syntax and diff faces without a local checkout."
  (with-temp-buffer
    (insert
     "--- a/example.el\n+++ b/example.el\n@@ -1 +1 @@\n-(defun old ())\n+(defun new ())\n")
    (let ((diff-font-lock-syntax nil))
      (omnigent-diff-mode)
      (font-lock-ensure)
      (goto-char (point-min))
      (dolist (face '(diff-removed diff-added))
        (search-forward "def")
        (should (eq face (get-text-property (point) 'face)))
        (should
         (eq
          'font-lock-keyword-face
          (get-char-property (point) 'face)))))))

(ert-deftest omnigent-diff-display-focus ()
  "Dim inactive hunks and preserve review underlines."
  (with-temp-buffer
    (insert
     "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n@@ -8 +8 @@\n same\n")
    (omnigent-diff-mode)
    (with-silent-modifications
      (omnigent-diff--index-lines))
    (goto-char (point-min))
    (search-forward "new")
    (let* ((first (point))
           (review
            (make-overlay
             (line-beginning-position) (line-end-position))))
      (overlay-put review 'face '(:underline t))
      (omnigent-diff--focus-hunk)
      (should
       (eq (get-char-property (- (point-max) 2) 'face) 'shadow))
      (search-forward "@@ -8")
      (omnigent-diff--focus-hunk)
      (should-not (eq (get-char-property (point) 'face) 'shadow))
      (should (eq (get-char-property first 'face) 'shadow))
      (should (equal (overlay-get review 'face) '(:underline t))))))

(provide 'omnigent-diff-display-test)
;;; omnigent-diff-display-test.el ends here
