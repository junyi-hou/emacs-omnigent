;;; omnigent-diff-test.el --- Tests for PR diff review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-diff-review-saves-inline-markdown ()
  "Save a comment in the diff buffer and preserve the original patch."
  (let ((revision '("https://example.org/pr/1" "base" "head"))
        (patch
         (concat
          "diff --git a/demo b/demo\n--- a/demo\n+++ b/demo\n"
          "@@ -2,3 +4,2 @@\n-old\n-also old\n+new\n context\n"))
        (window-count (length (window-list)))
        saved)
    (with-temp-buffer
      (insert patch)
      (omnigent-diff-mode)
      (setq
       omnigent-diff--revision revision
       omnigent--workspace-id "session")
      (with-silent-modifications
        (omnigent-diff--index-lines))
      (should (derived-mode-p 'diff-mode))
      (let ((old (omnigent-diff--line-position "demo" "LEFT" 2))
            (new (omnigent-diff--line-position "demo" "RIGHT" 4))
            (context (omnigent-diff--line-position "demo" "RIGHT" 5))
            (transient-mark-mode t))
        (should
         (equal
          context (omnigent-diff--line-position "demo" "LEFT" 4)))
        (goto-char old)
        (set-mark new)
        (activate-mark)
        (let ((anchor (cdr (omnigent-diff--range old new))))
          (should (equal (alist-get 'side anchor) "LEFT"))
          (should (= (alist-get 'start_line anchor) 2))
          (should (= (alist-get 'line anchor) 3)))
        (set-mark context)
        (should-error
         (omnigent-diff--range old context)
         :type 'user-error)
        (goto-char new)
        (set-mark (line-end-position))
        (cl-letf (((symbol-function 'omnigent-diff--review-supported)
                   (lambda (callback) (funcall callback)))
                  ((symbol-function 'omnigent-diff--save-comment)
                   (lambda (_id file anchor body callback)
                     (setq saved
                           `((id . "saved")
                             (path . ,file)
                             (body . ,body)
                             (anchor_metadata . ,anchor)))
                     (funcall callback saved nil))))
          (call-interactively #'omnigent-diff-add-comment)
          (insert "**First paragraph.**\n\nSecond paragraph.")
          (should-error
           (save-excursion
             (goto-char old)
             (insert "x"))
           :type 'text-read-only)
          (call-interactively #'omnigent-diff-add-comment))
        (should (= (length (window-list)) window-count))
        (should
         (equal
          (buffer-substring-no-properties
           (point-min) (point-max))
          patch))
        (should buffer-read-only)
        (should-not omnigent-diff--editor)
        (should
         (equal
          (alist-get
           'side (alist-get 'anchor_metadata saved))
          "RIGHT"))
        (should
         (= (alist-get 'line (alist-get 'anchor_metadata saved)) 4))
        (omnigent-diff--show-comments (current-buffer) (list saved))
        (let* ((overlays (overlays-in new context))
               (display (overlay-get (car overlays) 'after-string))
               (bold (string-match "First paragraph" display)))
          (should (= (length overlays) 1))
          (should (string-match-p "Second paragraph" display))
          (should (get-text-property bold 'face display)))))))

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
