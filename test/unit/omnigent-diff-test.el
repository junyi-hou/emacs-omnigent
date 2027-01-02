;;; omnigent-diff-test.el --- Tests for PR diff review -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-diff-colors ()
  "Distinguish added and removed markers only in review buffers."
  (with-temp-buffer
    (omnigent-diff-mode)
    (let ((added (cadr (assq 'diff-indicator-added face-remapping-alist)))
          (removed (cadr (assq 'diff-indicator-removed face-remapping-alist))))
      (should (plist-get added :foreground))
      (should (plist-get removed :foreground))
      (should-not (equal added removed)))
    (diff-mode)
    (should-not (assq 'diff-indicator-added face-remapping-alist))))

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
  "Keep a dotted underline when point leaves the comment range."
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
              (should
               (equal (overlay-get review 'face) '(:underline t)))
              (goto-char 12)
              (omnigent-diff--preview)
              (should hidden)
              (should
               (equal
                (overlay-get review 'face)
                '(:underline (:style dots)))))
          (when (buffer-live-p omnigent-diff--popup)
            (kill-buffer omnigent-diff--popup)))))))

(defmacro omnigent-diff-test--with-draft (&rest body)
  "Run BODY with the diff visible and preview frames disabled."
  (declare (indent 0))
  `(save-window-excursion
     (switch-to-buffer (current-buffer))
     (cl-letf (((symbol-function 'omnigent-diff--preview-available-p)
                #'ignore))
       ,@body)))

(ert-deftest omnigent-diff-review-draft-display ()
  "Highlight the source range until the user discards the draft."
  (with-temp-buffer
    (insert
     "--- a/demo\n+++ b/demo\n@@ -2 +4,2 @@\n-old\n+first\n+second\n")
    (omnigent-diff-mode)
    (with-silent-modifications
      (omnigent-diff--index-lines))
    (omnigent-diff-test--with-draft
      (save-current-buffer
        (omnigent-diff--edit-comment
         "demo" '((side . "RIGHT") (start_line . 4) (line . 5))))
      (let* ((editor omnigent-diff--editor)
             (draft (overlay-get editor 'draft)))
        (should
         (= (overlay-start editor)
            (omnigent-diff--line-position "demo" "RIGHT" 4)))
        (should (= (overlay-end editor) (line-end-position)))
        (should (equal (overlay-get editor 'face) '(:underline t)))
        (should (eq draft (window-buffer)))
        (with-current-buffer draft
          (should (derived-mode-p 'markdown-mode))
          (should (string-match-p "C-c C-c" header-line-format))
          (should (string-match-p "C-c C-k" header-line-format))
          (call-interactively #'omnigent-diff-cancel-comment))
        (should-not (buffer-live-p draft))
        (should-not (overlay-buffer editor))
        (should-not omnigent-diff--editor)))))

(ert-deftest omnigent-diff-review-saves-markdown ()
  "Save a draft comment and preserve the original patch."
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
      (makunbound (make-local-variable 'omnigent-diff--workspace-p))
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
        (let ((anchor (cdr (omnigent-diff--range new (mark)))))
          (should (assq 'start_line anchor))
          (should-not (alist-get 'start_line anchor))
          (should
           (string-match-p
            "\"start_line\":null" (json-encode anchor))))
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
          (omnigent-diff-test--with-draft
            (call-interactively #'omnigent-diff-add-comment)
            (should buffer-read-only)
            (with-current-buffer (overlay-get
                                  omnigent-diff--editor 'draft)
              (insert "**First paragraph.**\n\nSecond paragraph.")
              (call-interactively #'omnigent-diff-add-comment))))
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
        (let* ((overlays
                (seq-filter
                 (lambda (overlay)
                   (overlay-get overlay 'review-comment))
                 (overlays-in new context)))
               (display (overlay-get (car overlays) 'review-text))
               (bold (string-match "First paragraph" display)))
          (should (= (length overlays) 1))
          (should-not (overlay-get (car overlays) 'after-string))
          (should
           (equal
            (get-char-property new 'face)
            '(:underline (:style dots))))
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
        (omnigent-diff-test--with-draft
          (omnigent-diff-edit-comment)
          (with-current-buffer (overlay-get
                                omnigent-diff--editor 'draft)
            (insert " text")
            (omnigent-diff--submit-comment)))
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

(ert-deftest omnigent-diff-workspace-commit ()
  "Select a workspace commit and display its patch from its parent."
  (let ((head (make-string 40 ?d))
        prompted
        displayed)
    (cl-letf (((symbol-function 'omnigent-workspace-snapshots-p)
               (lambda (_id callback) (funcall callback nil)))
              ((symbol-function 'omnigent-workspace-branch-commits)
               (lambda (id
                        callback &optional _repository working-copy)
                 (should (equal id "s"))
                 (should-not working-copy)
                 (funcall callback
                          200
                          `(((object . ,head)
                             (subject . "Fix parser")
                             (body . "Details\nmore"))))))
              ((symbol-function 'completing-read)
               (lambda (_prompt choices _predicate require-match)
                 (should require-match)
                 (setq prompted
                       (funcall (plist-get
                                 completion-extra-properties
                                 :annotation-function)
                                "[0] ddddddd Fix parser"))
                 (car (all-completions "" choices))))
              ((symbol-function 'omnigent-workspace-commit-base)
               (lambda (_id commit callback &optional _repository)
                 (should (equal (alist-get 'object commit) head))
                 (funcall callback 200 "parent")))
              ((symbol-function 'omnigent-workspace-comparison-patch)
               (lambda (_id base to callback &optional _repository)
                 (should (equal (list base to) (list "parent" head)))
                 (funcall callback 200 "patch")))
              ((symbol-function 'omnigent--diff-result)
               (lambda (&rest args) (setq displayed args))))
      (omnigent-diff--workspace-commit "s"))
    (should (equal (substring-no-properties prompted) "  Details"))
    (should (equal displayed '("s" "commit/ddddddd" 200 "patch")))))

(ert-deftest omnigent-diff-workspace-base-selection ()
  "Compare two branch commits, accept the parent, or cancel."
  (let* ((head (make-string 40 ?a))
         (base (make-string 40 ?b))
         (commits
          `(((object . ,head) (subject . "Latest"))
            ((object . ,base) (subject . "Earlier"))))
         choice
         result)
    (cl-letf (((symbol-function 'omnigent-workspace-snapshots-p)
               (lambda (_id callback) (funcall callback nil)))
              ((symbol-function 'omnigent-workspace-branch-commits)
               (lambda (_id callback &rest _)
                 (funcall callback 200 commits)))
              ((symbol-function 'completing-read)
               (lambda (prompt choices &rest args)
                 (if (equal prompt "Workspace commit: ")
                     (let ((labels (all-completions "" choices)))
                       (should
                        (equal
                         labels
                         '("[0] bbbbbbb Earlier"
                           "[1] aaaaaaa Latest")))
                       (should
                        (eq
                         (completion-metadata-get
                          (completion-metadata "" choices nil)
                          'display-sort-function)
                         #'identity))
                       (cadr labels))
                   (should (equal prompt "Compare against: "))
                   (pcase choice
                     ('cancel (signal 'quit nil))
                     ('default (car (last args)))
                     (_ "[0] bbbbbbb Earlier")))))
              ((symbol-function 'omnigent-workspace-commit-base)
               (lambda (_id _commit callback &optional _repository)
                 (should (eq choice 'default))
                 (funcall callback 200 "parent")))
              ((symbol-function 'omnigent-workspace-comparison-patch)
               (lambda (_id from to _callback &optional _repository)
                 (setq result (list from to)))))
      (omnigent-diff--workspace-commit "s" t)
      (should (equal result (list base head)))
      (setq choice 'default)
      (omnigent-diff--workspace-commit "s" t)
      (should (equal result (list "parent" head)))
      (setq
       choice 'cancel
       result nil)
      (omnigent-diff--workspace-commit "s" t)
      (should-not result))))

(ert-deftest omnigent-diff-workspace-uncommitted ()
  "Compare the working-copy snapshot with HEAD or with a chosen commit."
  (let* ((snapshot (make-string 40 ?c))
         (base (make-string 40 ?b))
         (commits
          `(((object . ,snapshot)
             (subject . "Uncommitted changes")
             (workingCopy . t))
            ((object . ,base) (subject . "Earlier"))))
         asked
         bases
         choice
         requested
         displayed)
    (cl-letf (((symbol-function 'omnigent-workspace-snapshots-p)
               (lambda (_id callback) (funcall callback t)))
              ((symbol-function 'omnigent-workspace-branch-commits)
               (lambda (_id
                        callback &optional _repository working-copy)
                 (setq asked working-copy)
                 (funcall callback 200 commits)))
              ((symbol-function 'completing-read)
               (lambda (prompt choices &rest args)
                 (if (equal prompt "Workspace commit: ")
                     "ccccccc Uncommitted changes"
                   (setq bases (all-completions "" choices))
                   (if (eq choice 'default)
                       (car (last args))
                     "[0] bbbbbbb Earlier"))))
              ((symbol-function 'omnigent-workspace-comparison-patch)
               (lambda (&rest _)
                 (error "Compared committed revisions")))
              ((symbol-function 'omnigent-workspace-snapshot-patch)
               (lambda (_id from callback &optional _repository)
                 (setq requested from)
                 (funcall callback 200 "patch")))
              ((symbol-function 'omnigent--diff-result)
               (lambda (&rest args) (setq displayed args))))
      (omnigent-diff--workspace-commit "s")
      (should asked)
      (should-not requested)
      (should
       (equal displayed '("s" "commit/uncommitted" 200 "patch")))
      (omnigent-diff--workspace-commit "s" t)
      (should (equal requested base))
      (should (equal bases '("Parent" "[0] bbbbbbb Earlier")))
      (should
       (equal
        displayed '("s" "commit/bbbbbbb..uncommitted" 200 "patch")))
      (setq choice 'default)
      (omnigent-diff--workspace-commit "s" t)
      (should-not requested))))

(ert-deftest omnigent-diff-mode-map-bindings ()
  "Bind comment keys in the customizable diff keymap."
  (should (custom-variable-p 'omnigent-diff-mode-map))
  (should
   (eq
    (lookup-key omnigent-diff-mode-map (kbd "C-c a"))
    #'omnigent-diff-add-comment))
  (should
   (eq
    (lookup-key omnigent-diff-mode-map (kbd "C-c C-c"))
    #'omnigent-diff-attach-comments)))

(ert-deftest omnigent-diff-add-comment-current-line ()
  "Start a comment on the line at point when no region is active."
  (with-temp-buffer
    (insert
     "diff --git a/demo b/demo\n--- a/demo\n+++ b/demo\n"
     "@@ -2 +4,2 @@\n-old\n+first\n+second\n")
    (omnigent-diff-mode)
    (setq
     omnigent-diff--revision '("https://example.org/pr/1" "base" "head")
     omnigent--workspace-id "session")
    (with-silent-modifications
      (omnigent-diff--index-lines))
    (let ((transient-mark-mode t)
          started)
      (goto-char (omnigent-diff--line-position "demo" "RIGHT" 5))
      (forward-char 2)
      (deactivate-mark)
      (cl-letf (((symbol-function 'omnigent-diff--review-supported)
                 (lambda (callback) (funcall callback)))
                ((symbol-function 'omnigent-diff--edit-comment)
                 (lambda (file anchor)
                   (setq started (cons file anchor)))))
        (call-interactively #'omnigent-diff-add-comment))
      (should (equal (car started) "demo"))
      (should (equal (alist-get 'side (cdr started)) "RIGHT"))
      (should (= (alist-get 'line (cdr started)) 5))
      (should-not (alist-get 'start_line (cdr started))))))
