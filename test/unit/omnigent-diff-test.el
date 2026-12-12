;;; omnigent-diff-test.el --- Tests for PR diff review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent-diff)

(ert-deftest omnigent-diff-review-keeps-source-lines-aligned ()
  "Keep original line numbers and align the panes after a multiline comment."
  (let ((left (generate-new-buffer " *diff-left*"))
        (right (generate-new-buffer " *diff-right*"))
        (revision '("https://example.org/pr/1" "base" "head"))
        (patch
         (concat
          "diff --git a/demo b/demo\n--- a/demo\n+++ b/demo\n"
          "@@ -2,3 +4,2 @@\n-old\n-also old\n+new\n context\n")))
    (unwind-protect
        (let ((hunks (omnigent-diff--parse patch)))
          (should hunks)
          (with-current-buffer right
            (setq
             omnigent-diff--side "RIGHT"
             omnigent-diff--revision revision
             omnigent-diff--comments
             '(((path . "demo")
                (body . "First paragraph.\n\nSecond paragraph.")
                (anchor_metadata
                 (pr_url . "https://example.org/pr/1")
                 (base_sha . "base")
                 (head_sha . "head")
                 (side . "RIGHT")
                 (line . 4))))))
          (omnigent-diff--render left right hunks)
          (with-current-buffer right
            (should (omnigent-diff--goto-line "demo" 4))
            (let* ((start (point))
                   (end (line-end-position))
                   (transient-mark-mode t))
              (set-mark end)
              (setq mark-active t)
              (should
               (equal
                (omnigent-diff--range start end)
                '("demo"
                  (pr_url . "https://example.org/pr/1")
                  (base_sha . "base")
                  (head_sha . "head")
                  (side . "RIGHT")
                  (line . 4)))))
            (should (search-forward "Second paragraph." nil t))
            (should-not
             (get-text-property (point) 'omnigent-diff-line))
            (should (omnigent-diff--goto-line "demo" 5))
            (let ((row (line-number-at-pos)))
              (with-current-buffer left
                (should (omnigent-diff--goto-line "demo" 4))
                (should (= row (line-number-at-pos)))))))
      (kill-buffer left)
      (kill-buffer right))))

(ert-deftest omnigent-diff-review-lists-vector-pages ()
  "Collect matching draft comments across JSON array pages."
  (let* ((url "https://example.org/pr/1")
         (comment
          `((id . "one")
            (status . "draft")
            (anchor_metadata (pr_url . ,url))))
         (other
          `((id . "two")
            (status . "draft")
            (anchor_metadata (pr_url . ,url))))
         (pages
          (list
           `((comments . [,comment])
             (next_cursor . "next"))
           `((comments . [,other]))))
         paths
         result)
    (cl-letf (((symbol-function 'omnigent-transport--request)
               (lambda (_id _method path callback)
                 (push path paths)
                 (funcall callback 200 (pop pages)))))
      (omnigent-diff--list-comments
       "session" url
       (lambda (comments) (setq result comments))))
    (should (equal result (list comment other)))
    (should (string-suffix-p "&after=next" (car paths)))))

(provide 'omnigent-diff-test)
;;; omnigent-diff-test.el ends here
