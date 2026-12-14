;;; omnigent-diff-test.el --- Tests for PR diff review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-diff-preview-placement ()
  "Put the preview below right or above left when space runs out."
  (cl-letf (((symbol-function 'posn-at-point)
             (lambda (&rest _) '(nil 1 (30 . 40) 0)))
            ((symbol-function 'window-inside-pixel-edges)
             (lambda (&rest _) '(10 10 100 100))))
    (let ((info
           '(:position
             1
             :font-width 5
             :font-height 10
             :posframe-width 30
             :posframe-height 20
             :parent-frame-width 100
             :parent-frame-height 100)))
      (should
       (equal (omnigent-diff--preview-position info) '(45 . 60)))
      (should
       (equal
        (omnigent-diff--preview-position
         (append
          '(:parent-frame-width 70 :parent-frame-height 75) info))
        '(10 . 30))))))

(ert-deftest omnigent-diff-preview-range ()
  "Show the comment inside its range and clear it on exit."
  (with-temp-buffer
    (insert "+one\n+two\n+three\n")
    (let ((review (make-overlay 1 10))
          shown
          hidden)
      (overlay-put review 'review-comment t)
      (overlay-put review 'review-text "Review")
      (cl-letf (((symbol-function 'omnigent-diff--preview-available-p)
                 #'always)
                ((symbol-function 'posframe-show)
                 (lambda (_buffer &rest args)
                   (setq shown (plist-get args :string))))
                ((symbol-function 'posframe-hide)
                 (lambda (_) (setq hidden t))))
        (unwind-protect
            (progn
              (goto-char 8)
              (omnigent-diff--preview)
              (should (equal shown "Review"))
              (should (eq (overlay-get review 'face) 'highlight))
              (goto-char 12)
              (omnigent-diff--preview)
              (should hidden)
              (should-not (overlay-get review 'face)))
          (when (buffer-live-p omnigent-diff--popup)
            (kill-buffer omnigent-diff--popup)))))))

(ert-deftest omnigent-diff-review-draft-display ()
  "Show draft boundaries, Markdown, and the active source range."
  (with-temp-buffer
    (let ((patch
           (concat
            "--- a/demo\n+++ b/demo\n"
            "@@ -2 +4,2 @@\n-old\n+first\n+second\n")))
      (insert patch)
      (omnigent-diff-mode)
      (with-silent-modifications
        (omnigent-diff--index-lines))
      (omnigent-diff--edit-comment
       "demo" '((side . "RIGHT") (start_line . 4) (line . 5)))
      (let* ((editor omnigent-diff--editor)
             (lines (overlay-get editor 'review-lines))
             (start (overlay-start editor)))
        (should
         (string-match-p
          (regexp-quote "demo:4-5 (new)")
          (overlay-get editor 'before-string)))
        (should
         (string-match-p
          "End review draft" (overlay-get editor 'after-string)))
        (should
         (= (overlay-start lines)
            (omnigent-diff--line-position "demo" "RIGHT" 4)))
        (should (= (overlay-end lines) start))
        (should (eq (overlay-get lines 'face) 'region))
        (insert "**Bold**")
        (font-lock-ensure start (point))
        (should
         (memq
          'markdown-bold-face
          (ensure-list (get-text-property (+ start 2) 'face))))
        (should-not (get-text-property start 'invisible))
        (goto-char (overlay-start lines))
        (run-hooks 'post-command-hook)
        (should-not (overlay-get lines 'face))
        (goto-char (overlay-end editor))
        (run-hooks 'post-command-hook)
        (should (eq (overlay-get lines 'face) 'region))
        (omnigent-diff--close-editor)
        (should-not (overlay-buffer lines))
        (should
         (equal
          (buffer-substring-no-properties
           (point-min) (point-max))
          patch))))))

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
               (display (overlay-get (car overlays) 'review-text))
               (bold (string-match "First paragraph" display)))
          (should (= (length overlays) 1))
          (should-not (overlay-get (car overlays) 'after-string))
          (should (string-match-p "Second paragraph" display))
          (should (get-text-property bold 'face display)))))))

(ert-deftest omnigent-diff-review-change-at-point ()
  "Edit and delete the same comment from its first source line."
  (with-temp-buffer
    (insert
     "--- a/demo\n+++ b/demo\n@@ -2 +4,2 @@\n-old\n+first\n+second\n")
    (omnigent-diff-mode)
    (with-silent-modifications
      (omnigent-diff--index-lines))
    (setq
     omnigent--workspace-id "session"
     omnigent-diff--revision '("url" "base" "head"))
    (let* ((first (omnigent-diff--line-position "demo" "RIGHT" 4))
           (last (omnigent-diff--line-position "demo" "RIGHT" 5))
           (transient-mark-mode t)
           (range
            (progn
              (goto-char first)
              (set-mark (1+ last))
              (omnigent-diff--range first (1+ last))))
           (comment
            `((id . "one")
              (path . "demo")
              (body . "old")
              (anchor_metadata . ,(cdr range))))
           methods)
      (omnigent-diff--show-comments (current-buffer) (list comment))
      (goto-char first)
      (cl-letf (((symbol-function 'omnigent-diff--review-supported)
                 (lambda (callback) (funcall callback)))
                ((symbol-function 'yes-or-no-p) (lambda (_) t))
                ((symbol-function 'omnigent-transport--request)
                 (lambda (_id method path callback &optional data)
                   (should (string-suffix-p "/comments/one" path))
                   (push method methods)
                   (when data
                     (should (equal data '((body . "old text"))))
                     (setf (alist-get 'body comment) "old text"))
                   (funcall callback 200 comment))))
        (omnigent-diff-edit-comment)
        (insert " text")
        (omnigent-diff--submit-comment)
        (goto-char first)
        (omnigent-diff-delete-comment)
        (should (equal methods '("DELETE" "PATCH")))
        (should-not omnigent-diff--comments)
        (should-error
         (omnigent-diff-edit-comment)
         :type 'user-error)))))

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
