;;; omnigent-diff.el --- Server diff views -*- lexical-binding: t; -*-

;;; Code:
(require 'cl-lib)
(require 'diff-mode)
(require 'face-remap)
(require 'json)
(require 'url-util)
(require 'omnigent-conversation)
(require 'omnigent-sessions)
(require 'omnigent-transport)
(require 'omnigent-workspace)
(require 'seq)
(require 'subr-x)

(defvar-local omnigent-diff--workspace-p nil
  "Non-nil for a workspace patch.")

(defvar-local omnigent-diff--revision nil
  "PR URL and immutable revisions for this diff.")
(defvar-local omnigent-diff--comments nil
  "IDs of saved review comments displayed in this diff.")
(defvar-local omnigent-diff--editor nil
  "Overlay that tracks the current review draft.")
(defvar-local omnigent--workspace-id nil
  "Session ID for the current diff buffer.")

(defvar-local omnigent-diff--active-hunk nil
  "Hunk overlay at point, or nil outside a hunk.")

(defun omnigent-diff--focus-hunk ()
  "Restore the hunk at point and dim the previous hunk."
  (let ((hunk
         (seq-find
          (lambda (overlay)
            (overlay-get overlay 'omnigent-diff-hunk))
          (overlays-at (point)))))
    (unless (eq hunk omnigent-diff--active-hunk)
      (when omnigent-diff--active-hunk
        (overlay-put omnigent-diff--active-hunk 'face 'shadow))
      (when hunk
        (overlay-put hunk 'face nil))
      (setq omnigent-diff--active-hunk hunk))))

(define-derived-mode omnigent-diff-mode diff-mode "Omnigent Diff"
  "Display a unified server patch."
  (setq buffer-read-only t)
  (buffer-disable-undo)
  (setq-local diff-update-on-the-fly nil)
  ;; Server patches need not have a local checkout.
  (setq-local diff-font-lock-syntax 'hunk-only)
  (let ((dark (eq (frame-parameter nil 'background-mode) 'dark)))
    (face-remap-add-relative
     'diff-indicator-added :foreground (if dark "#7bc88c" "#1a7f37"))
    (face-remap-add-relative
     'diff-indicator-removed :foreground (if dark "#ed8885" "#cf222e"))
    (dolist (row '((diff-added "#e6ffec" "#12261e" t)
                   (diff-removed "#ffebe9" "#2c161b" t)
                   (diff-refine-added "#abf2bc" "#173a26" nil)
                   (diff-refine-removed "#ffcecb" "#481f24" nil)
                   (diff-hunk-header "#ddf4ff" "#152b42" t)
                   (diff-file-header "#f6f8fa" "#161b22" t)))
      (face-remap-add-relative
       (car row)
       :background (if dark (nth 2 row) (nth 1 row))
       :foreground (face-foreground 'default nil t)
       :extend (nth 3 row))))
  (add-hook 'post-command-hook #'omnigent-diff--focus-hunk nil t)
  (add-hook 'post-command-hook #'omnigent-diff--preview nil t)
  (add-hook 'window-selection-change-functions
            (lambda (_window) (omnigent-diff--clear-preview))
            nil
            t)
  (add-hook 'kill-buffer-hook #'omnigent-diff--delete-preview nil t)
  (add-to-invisibility-spec 'markdown-markup))

(defun omnigent-diff--index-lines ()
  "Record file, hunk, and source line numbers on unified patch lines."
  (let (left
        right
        hunk
        old
        new
        (old-count 0)
        (new-count 0))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (cond
         ((or (> old-count 0) (> new-count 0))
          (let* ((prefix (char-after))
                 (before (memq prefix '(?- ?\s)))
                 (after (memq prefix '(?+ ?\s))))
            (cond
             ((and (or before after)
                   (or (not before) (> old-count 0))
                   (or (not after) (> new-count 0)))
              (put-text-property
               (point)
               (line-beginning-position 2)
               'omnigent-diff-source
               (list
                (or right left)
                hunk
                (and before old)
                (and after new)))
              (when before
                (cl-incf old)
                (cl-decf old-count))
              (when after
                (cl-incf new)
                (cl-decf new-count))
              (when (and (zerop old-count) (zerop new-count))
                (let ((overlay
                       (make-overlay
                        hunk (line-beginning-position 2))))
                  (overlay-put overlay 'omnigent-diff-hunk t)
                  (overlay-put overlay 'priority 1)
                  (overlay-put overlay 'face 'shadow))))
             ((not (eq prefix ?\\))
              (setq
               old-count 0
               new-count 0)))))
         ((looking-at "diff --git ")
          (setq
           left nil
           right nil))
         ((looking-at "--- \\(.*\\)$")
          (setq left
                (omnigent-diff--patch-path (match-string 1) "a/")))
         ((looking-at "[+][+][+] \\(.*\\)$")
          (setq right
                (omnigent-diff--patch-path (match-string 1) "b/")))
         ((and
           (or left right)
           (looking-at
            "@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? [+]\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"))
          (setq
           hunk (point)
           old (string-to-number (match-string 1))
           old-count (string-to-number (or (match-string 2) "1"))
           new (string-to-number (match-string 3))
           new-count (string-to-number (or (match-string 4) "1")))))
        (forward-line 1)))))

(defun omnigent-diff--patch-path (name prefix)
  "Read NAME from a patch header and remove its Git PREFIX."
  (let ((path (car (split-string name "\t"))))
    (when (string-prefix-p "\"" path)
      ;; Git quotes non-ASCII file names as octal UTF-8 bytes.
      (setq path
            (condition-case nil
                (decode-coding-string
                 (encode-coding-string (read path) 'raw-text) 'utf-8)
              (error
               nil))))
    (when (and path (not (equal path "/dev/null")))
      (string-remove-prefix prefix path))))

(defun omnigent-diff--revision-from-anchor (anchor)
  "Return the PR URL and revision pair recorded in ANCHOR."
  (mapcar
   (lambda (key) (alist-get key anchor)) '(pr_url base_sha head_sha)))

(defun omnigent-diff--range (begin end)
  "Return the file and anchor for the lines from BEGIN to END."
  (unless (and (or omnigent-diff--revision omnigent-diff--workspace-p)
               (< begin end))
    (user-error "Select lines in a workspace or full PR diff"))
  (let* ((source (get-text-property begin 'omnigent-diff-source))
         (file (nth 0 source))
         (hunk (nth 1 source))
         (left t)
         (right t))
    (save-excursion
      (goto-char begin)
      (while (< (point) end)
        (let ((line
               (get-text-property (point) 'omnigent-diff-source)))
          (unless (and file (eql hunk (nth 1 line)))
            (user-error "Select source lines within one hunk"))
          (setq
           left (and left (nth 2 line))
           right (and right (nth 3 line))))
        (forward-line 1)))
    (unless (or left right)
      (user-error "Select lines from one side of the diff"))
    (let ((first
           (nth
            (if right
                3
              2)
            source))
          (last (or right left)))
      (pcase-let ((`(,url ,base ,head)
                   (or omnigent-diff--revision '(nil nil nil))))
        (cons
         file
         `((pr_url . ,url)
           (base_sha . ,base) (head_sha . ,head)
           (side
            .
            ,(if right
                 "RIGHT"
               "LEFT"))
           (line . ,last)
           ;; The server requires the key and takes null for one line.
           (start_line
            .
            ,(unless (= first last)
               first))))))))

(defun omnigent-diff--comments-path (id)
  "Return the session comments route for ID."
  (omnigent-transport--session-path id "/comments"))

(defun omnigent-diff--review-supported (callback)
  "Call CALLBACK if the server advertises PR comment support."
  (omnigent-transport-request
   "GET" "/v1/info"
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (message "%s"
                (omnigent-transport-error-message
                 "Check PR comment support" status body)))
      ((eq (alist-get 'comment_anchor_metadata body) t)
       (funcall callback))
      (t
       (message
        "This server does not support session PR comments"))))))

(defun omnigent-diff--list-comments
    (id url callback &optional cursor collected)
  "Read saved comments for ID and URL, following CURSOR with COLLECTED results."
  (omnigent-transport--request
   id "GET"
   (concat
    (omnigent-diff--comments-path id) "?include_pr_comments=true"
    (when cursor
      (concat "&after=" (url-hexify-string cursor))))
   (lambda (status body)
     (if (omnigent-transport-success-p status)
         (let ((comments (append (alist-get 'comments body) nil))
               (next (alist-get 'next_cursor body)))
           (setq collected
                 (nconc
                  collected
                  (seq-filter
                   (lambda (comment)
                     (and (equal
                           "draft"
                           (alist-get 'status comment))
                          (equal
                           url
                           (alist-get
                            'pr_url
                            (alist-get 'anchor_metadata comment)))))
                   comments)))
           (if (and (stringp next) (not (equal cursor next)))
               (omnigent-diff--list-comments id url callback
                                             next
                                             collected)
             (funcall callback collected)))
       (message "%s"
                (omnigent-transport-error-message
                 "Read PR comments" status body))))))

(defun omnigent-diff--same-anchor-p (expected actual)
  "Return non-nil if EXPECTED and ACTUAL describe the same source range."
  (seq-every-p
   (lambda (key)
     (equal (alist-get key expected) (alist-get key actual)))
   '(pr_url base_sha head_sha side line start_line)))

(defun omnigent-diff--save-comment (id file anchor body callback)
  "Save BODY for session ID, FILE and ANCHOR, then call CALLBACK."
  (omnigent-transport--request
   id "POST" (omnigent-diff--comments-path id)
   (lambda (status result)
     (cond
      ((not (omnigent-transport-success-p status))
       (funcall callback
                nil
                (omnigent-transport-error-message
                 "Save PR comment" status result)))
      ((and (stringp (alist-get 'id result))
            (equal id (alist-get 'conversation_id result))
            (equal file (alist-get 'path result))
            (omnigent-diff--same-anchor-p
             anchor (alist-get 'anchor_metadata result)))
       (funcall callback result nil))
      (t
       (funcall
        callback
        nil
        "The server did not return the requested PR comment anchor")
       (when-let* ((comment-id (alist-get 'id result)))
         (omnigent-transport--request
          id "DELETE"
          (concat
           (omnigent-diff--comments-path id)
           "/"
           (url-hexify-string comment-id))
          (lambda (delete-status delete-body)
            (unless (or (omnigent-transport-success-p delete-status)
                        (eq 404 delete-status))
              (message "%s"
                       (omnigent-transport-error-message
                        "Remove comment with incorrect anchor"
                        delete-status
                        delete-body)))))))))
   `((path . ,file)
     (body . ,body)
     (start_index . 0)
     (end_index . 0)
     (anchor_metadata . ,anchor))))

(defun omnigent-diff--line-position (file side line)
  "Return the patch position for FILE, SIDE, and source LINE."
  (when (and (member side '("LEFT" "RIGHT")) (integerp line))
    (let ((index
           (if (equal side "LEFT")
               2
             3))
          (pos (point-min)))
      (catch 'found
        (while (< pos (point-max))
          (let ((source
                 (get-text-property pos 'omnigent-diff-source)))
            (when (and (equal file (car source))
                       (eql line (nth index source)))
              (throw 'found pos)))
          (setq pos
                (next-single-property-change pos 'omnigent-diff-source
                                             nil
                                             (point-max))))))))

(defun omnigent-diff--open-draft (editor)
  "Open a Markdown buffer for EDITOR."
  (omnigent-diff--clear-preview)
  (let ((draft (generate-new-buffer "*Omnigent review draft*"))
        (source (current-buffer)))
    (overlay-put editor 'draft draft)
    (overlay-put editor 'face '(:underline t))
    (with-current-buffer draft
      (markdown-mode)
      (use-local-map
       (make-composed-keymap omnigent-diff-draft-map
                             (current-local-map)))
      (setq-local header-line-format
                  (substitute-command-keys
                   (concat
                    "  \\[omnigent-diff-add-comment] Save"
                    "  \\[omnigent-diff-cancel-comment] Discard")))
      (setq-local omnigent-diff--editor editor)
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (when (overlay-buffer editor)
                    (with-current-buffer source
                      (delete-overlay editor)
                      (setq omnigent-diff--editor nil))))
                nil t))
    (pop-to-buffer draft)))

(defun omnigent-diff--edit-comment (file anchor)
  "Open a draft on FILE at ANCHOR."
  (when-let* ((side (alist-get 'side anchor))
              (line (alist-get 'line anchor))
              (pos (omnigent-diff--line-position file side line)))
    (goto-char pos)
    (end-of-line)
    (deactivate-mark)
    (setq omnigent-diff--editor
          (make-overlay
           (or (omnigent-diff--line-position
                file side
                (alist-get 'start_line anchor))
               pos)
           (point)))
    (overlay-put omnigent-diff--editor 'file file)
    (overlay-put omnigent-diff--editor 'anchor anchor)
    (omnigent-diff--open-draft omnigent-diff--editor)))

(defun omnigent-diff--close-editor ()
  "Close the draft buffer and let its kill hook remove the highlight."
  (let ((draft (overlay-get omnigent-diff--editor 'draft)))
    (when-let* ((window (get-buffer-window draft t)))
      (quit-window t window))
    (when (buffer-live-p draft)
      (kill-buffer draft))))

(defun omnigent-diff--comment-at-point ()
  "Return the saved comment overlay at point, prompting for overlaps."
  (when omnigent-diff--editor
    (user-error "Save or cancel the current draft first"))
  (let ((choices
         (delq
          nil
          (mapcar
           (lambda (overlay)
             (when-let* ((comment
                          (overlay-get overlay 'review-comment)))
               (when (overlay-get overlay 'pending)
                 (user-error "The comment is being saved"))
               (cons
                (format "%s (%s)"
                        (alist-get 'body comment)
                        (alist-get 'id comment))
                overlay)))
           (overlays-at (line-beginning-position))))))
    (cond
     ((null choices)
      (user-error "No review comment at point"))
     ((cdr choices)
      (cdr
       (assoc (completing-read "Comment: " choices nil t) choices)))
     (t
      (cdar choices)))))

(defun omnigent-diff--change-comment (overlay body callback)
  "Replace OVERLAY's comment with BODY or delete it if nil, then call CALLBACK."
  (let* ((id omnigent--workspace-id)
         (key (alist-get 'id (overlay-get overlay 'review-comment)))
         (method
          (if body
              "PATCH"
            "DELETE")))
    (overlay-put overlay 'pending t)
    (omnigent-transport--request
     id method
     (concat
      (omnigent-diff--comments-path id) "/" (url-hexify-string key))
     (lambda (status result)
       (overlay-put overlay 'pending nil)
       (when-let* ((buffer (overlay-buffer overlay)))
         (with-current-buffer buffer
           (if (omnigent-transport-success-p status)
               (progn
                 (delete-overlay overlay)
                 (setq omnigent-diff--comments
                       (delete key omnigent-diff--comments))
                 (funcall callback result nil))
             (funcall callback
                      nil
                      (omnigent-transport-error-message
                       "Change PR comment" status result))))))
     (when body
       `((body . ,body))))))

(defun omnigent-diff--submit-comment ()
  "Save the current review draft."
  (let* ((editor omnigent-diff--editor)
         (source (overlay-buffer editor))
         (draft (overlay-get editor 'draft))
         (body
          (with-current-buffer draft
            (string-trim
             (buffer-substring-no-properties
              (point-min) (point-max))))))
    (when (overlay-get editor 'pending)
      (user-error "The comment is being saved"))
    (when (string-empty-p body)
      (user-error "The comment is empty"))
    (overlay-put editor 'pending t)
    (with-current-buffer draft
      (setq buffer-read-only t))
    (with-current-buffer source
      (condition-case err
          (funcall (if-let* ((original
                              (overlay-get editor 'original)))
                       (apply-partially
                        #'omnigent-diff--change-comment
                        original)
                     (apply-partially #'omnigent-diff--save-comment
                                      omnigent--workspace-id
                                      (overlay-get editor 'file)
                                      (overlay-get editor 'anchor)))
                   body
                   (lambda (comment error)
                     (when (and (buffer-live-p source)
                                (buffer-live-p draft))
                       (with-current-buffer source
                         (overlay-put editor 'pending nil)
                         (if comment
                             (progn
                               (omnigent-diff--close-editor)
                               (omnigent-diff--show-comments
                                source (list comment))
                               (message "Saved PR comment"))
                           (with-current-buffer draft
                             (setq buffer-read-only nil))
                           (message "%s" error))))))
        ((error quit)
         (when (eq omnigent-diff--editor editor)
           (overlay-put editor 'pending nil)
           (with-current-buffer draft
             (setq buffer-read-only nil)))
         (signal (car err) (cdr err)))))))

(defvar-local omnigent-diff--popup nil
  "Posframe buffer for this diff.")

(defvar-local omnigent-diff--active-reviews nil
  "Comment overlays highlighted at point.")

(declare-function posframe-workable-p "posframe" ())
(declare-function posframe-show "posframe")
(declare-function posframe-hide "posframe")
(declare-function posframe-hidehandler-when-buffer-switch "posframe")
(declare-function posframe-delete "posframe")

(defun omnigent-diff--preview-available-p ()
  "Return non-nil when this display supports review posframes."
  (and (display-graphic-p) (require 'posframe) (posframe-workable-p)))

(defun omnigent-diff--preview-position (info)
  "Place the preview below right of point or above left using INFO."
  (let* ((window (plist-get info :parent-window))
         (edges (window-inside-pixel-edges window))
         (xy
          (posn-x-y
           (posn-at-point (plist-get info :position) window)))
         (x (+ (car edges) (or (car xy) 0)))
         (y (+ (cadr edges) (or (cdr xy) 0)))
         (right (+ x (plist-get info :font-width)))
         (below (+ y (plist-get info :font-height)))
         (width (plist-get info :posframe-width))
         (height (plist-get info :posframe-height)))
    (if (and (<= (+ right width) (plist-get info :parent-frame-width))
             (<= (+ below height)
                 (plist-get info :parent-frame-height)))
        (cons right below)
      (cons (max 0 (- x width)) (max 0 (- y height))))))

(defun omnigent-diff--clear-preview ()
  "Restore the dotted underlines and hide the preview."
  (dolist (review omnigent-diff--active-reviews)
    (overlay-put review 'face '(:underline (:style dots))))
  (setq omnigent-diff--active-reviews nil)
  (when (buffer-live-p omnigent-diff--popup)
    (posframe-hide omnigent-diff--popup)))

(defun omnigent-diff--delete-preview ()
  "Close the draft and preview when closing this diff."
  (when omnigent-diff--editor
    (omnigent-diff--close-editor))
  (when (buffer-live-p omnigent-diff--popup)
    (posframe-delete omnigent-diff--popup)))

(defun omnigent-diff--preview ()
  "Highlight saved review ranges at point and preview their Markdown."
  (let ((reviews
         (unless omnigent-diff--editor
           (seq-filter
            (lambda (overlay)
              (overlay-get overlay 'review-comment))
            (overlays-at (line-beginning-position))))))
    (unless (equal reviews omnigent-diff--active-reviews)
      (omnigent-diff--clear-preview)
      (setq omnigent-diff--active-reviews reviews)
      (dolist (review reviews)
        (overlay-put review 'face '(:underline t))))
    (when (and reviews (omnigent-diff--preview-available-p))
      (unless (buffer-live-p omnigent-diff--popup)
        (setq omnigent-diff--popup
              (generate-new-buffer " *Omnigent review*")))
      (posframe-show
       omnigent-diff--popup
       :position (point)
       :string
       (mapconcat (lambda (review)
                    (overlay-get review 'review-text))
                  reviews
                  "\n\n")
       :border-width 1
       :border-color (face-foreground 'default nil t)
       :max-width 72
       :max-height 15
       :hidehandler #'posframe-hidehandler-when-buffer-switch
       :poshandler #'omnigent-diff--preview-position))))

(defun omnigent-diff--show-comments (buffer comments)
  "Add the new saved COMMENTS to BUFFER without changing patch text."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (save-excursion
        (dolist (comment comments)
          (let ((anchor (alist-get 'anchor_metadata comment)))
            (when (and (equal
                        omnigent-diff--revision
                        (omnigent-diff--revision-from-anchor anchor))
                       (not
                        (member
                         (alist-get 'id comment)
                         omnigent-diff--comments)))
              (when-let* ((pos
                           (omnigent-diff--line-position
                            (alist-get 'path comment)
                            (alist-get 'side anchor)
                            (alist-get 'line anchor))))
                (goto-char pos)
                (let* ((text
                        (with-temp-buffer
                          (insert
                           (string-trim (alist-get 'body comment)))
                          (omnigent-conversation--markdown-apply
                           (point-min) (point-max) t)
                          (remove-list-of-text-properties
                           (point-min)
                           (point-max)
                           '(keymap mouse-face))
                          (buffer-string)))
                       (end (line-end-position))
                       (start
                        (or (omnigent-diff--line-position
                             (alist-get 'path comment)
                             (alist-get 'side anchor)
                             (alist-get 'start_line anchor))
                            pos))
                       (overlay (make-overlay start end)))
                  (overlay-put overlay 'review-comment comment)
                  ;; Keep the underline above the inactive hunk's shadow.
                  (overlay-put overlay 'priority 2)
                  (overlay-put
                   overlay 'face '(:underline (:style dots)))
                  (overlay-put
                   overlay 'review-text
                   (concat
                    (propertize
                     (concat
                      "Review (" (omnigent-diff--label comment) ")\n")
                     'face 'font-lock-comment-face)
                    text))
                  (push (alist-get 'id comment)
                        omnigent-diff--comments))))))))))

(defun omnigent-diff--visit (id comment)
  "Visit the immutable diff anchor for COMMENT from session ID."
  (let* ((anchor (alist-get 'anchor_metadata comment))
         (revision (omnigent-diff--revision-from-anchor anchor))
         (name
          (omnigent-diff--buffer-name id (car revision) revision))
         (navigate
          (lambda (buffer)
            (pop-to-buffer buffer)
            (if-let* ((pos
                       (omnigent-diff--line-position
                        (alist-get 'path comment)
                        (alist-get 'side anchor)
                        (alist-get 'line anchor))))
                (goto-char pos)
              (message
               "This patch does not contain the comment's line")))))
    (if-let* ((buffer (get-buffer name)))
        (funcall navigate buffer)
      (let ((progress "Fetching diff from PR..."))
        (message "%s" progress)
        (omnigent-transport--request
         id "GET"
         (omnigent-transport--session-path
          id
          (concat
           "/resources/github/diff?pr_url="
           (url-hexify-string (car revision))
           "&base_sha="
           (url-hexify-string (nth 1 revision))
           "&head_sha="
           (url-hexify-string (nth 2 revision))))
         (lambda (status body)
           (when (equal (current-message) progress)
             (message nil))
           (if (and (omnigent-transport-success-p status)
                    (equal
                     (cdr revision)
                     (list
                      (alist-get 'base_sha body)
                      (alist-get 'head_sha body)))
                    (stringp (alist-get 'patch body)))
               (when-let* ((buffer
                            (omnigent--diff-result
                             id
                             (car revision)
                             status
                             (alist-get 'patch body)
                             revision)))
                 (funcall navigate buffer))
             (message
              "Could not open the comment's original PR revision"))))))))

(defun omnigent-diff--snapshot (comment)
  "Encode COMMENT in the upstream agent review snapshot format."
  (let ((json
         (replace-regexp-in-string (regexp-quote "[Attached")
                                   "\\u005bAttached"
                                   (json-encode comment)
                                   t
                                   t)))
    (concat "```local-review-comment\n" json "\n```")))

(defun omnigent-diff--label (comment)
  "Return a display label for COMMENT."
  (let* ((anchor (alist-get 'anchor_metadata comment))
         (line (alist-get 'line anchor))
         (first (or (alist-get 'start_line anchor) line)))
    (format "%s:%s (%s)"
            (alist-get 'path comment)
            (if (= first line)
                line
              (format "%s-%s" first line))
            (if (equal (alist-get 'side anchor) "LEFT")
                "old"
              "new"))))

(defun omnigent-diff--buffer-name (id target revision)
  "Return the diff buffer name for ID, TARGET, and REVISION."
  (format "*omnigent-diff: %s:%s%s*"
          id
          (if (eq target :workspace)
              "workspace"
            target)
          (if revision
              (format "@%s..%s" (nth 1 revision) (nth 2 revision))
            "")))

(defun omnigent--diff-result
    (id target status diff &optional revision repository)
  "Display successful DIFF for ID and TARGET with optional REVISION and REPOSITORY."
  (when (omnigent-transport-success-p status)
    (if (string-empty-p diff)
        (progn
          (message "No diff available for %s"
                   (if (eq target :workspace)
                       "this workspace"
                     target))
          nil)
      (let* ((name
              (omnigent-diff--buffer-name
               id
               (if repository
                   (concat repository "/workspace")
                 target)
               revision))
             (cached (and revision (get-buffer name)))
             (buffer (or cached (get-buffer-create name))))
        (unless cached
          (with-current-buffer buffer
            (let ((inhibit-read-only t))
              (setq default-directory (expand-file-name "~/" "/"))
              (erase-buffer)
              (insert diff)
              (omnigent-diff-mode)
              (setq
               omnigent--workspace-id id
               omnigent-diff--revision revision
               omnigent-diff--workspace-p (eq target :workspace))
              (when (or revision omnigent-diff--workspace-p)
                (with-silent-modifications
                  (omnigent-diff--index-lines)))
              (set-buffer-modified-p nil)
              (goto-char (point-min))))
          (when revision
            (omnigent-diff--review-supported
             (lambda ()
               (omnigent-diff--list-comments
                id (car revision)
                (apply-partially #'omnigent-diff--show-comments
                                 buffer))))))
        (pop-to-buffer buffer)))))

(defun omnigent-diff--commit-table (choices)
  "Keep CHOICES in stack order during completion."
  (lambda (string pred action)
    (if (eq action 'metadata)
        '(metadata
          (display-sort-function . identity)
          (cycle-sort-function . identity))
      (complete-with-action action choices string pred))))

(defun omnigent-session--read-pr-commit (commits &optional compare)
  "Read a commit from COMMITS and return its full SHA, or nil on quit.
When COMPARE is non-nil, prompt for a base and label related PRs."
  (let ((choices
         (seq-map-indexed
          (lambda (commit index)
            (let ((sha (alist-get 'sha commit)))
              (cons
               (format "[%d] %s %s%s"
                       index
                       (substring sha 0 7)
                       (alist-get 'title commit)
                       (if-let* ((related
                                  (and compare
                                       (seq-into
                                        (alist-get
                                         'head_of commit)
                                        'list))))
                           (format " (head of %s)"
                                   (mapconcat (lambda (pr)
                                                (format "PR #%s"
                                                        (alist-get
                                                         'number pr)))
                                              related
                                              ", "))
                         ""))
               sha)))
          commits)))
    (if choices
        (condition-case nil
            (cdr
             (assoc
              (completing-read (if compare
                                   "Compare base commit to PR HEAD: "
                                 "PR commit: ")
                               (omnigent-diff--commit-table choices)
                               nil t)
              choices))
          (quit
           nil))
      (message "No commits available for this PR")
      nil)))

(defun omnigent-diff--pull-request (&optional commit)
  "Show the diff for the linked PR at point.
With prefix argument COMMIT, select one commit and show its diff.
With a double prefix, compare a selected base commit to the PR head."
  (pcase-let ((`(,id . ,url)
               (or (get-text-property
                    (line-beginning-position)
                    'omnigent-session-resource)
                   (user-error "No pull request at point")))
              (compare (equal commit '(16)))
              (buffer (current-buffer))
              (generation omnigent-transport--generation))
    (cl-labels
     ((linked-p
       () "Return non-nil if the original PR is still linked."
       (and (= generation omnigent-transport--generation)
            (buffer-live-p buffer)
            (cl-find
             url
             (gethash id omnigent-session--pull-requests)
             :key (lambda (pr) (alist-get 'url pr))
             :test #'equal)))
      (request
       (route query action callback &optional fallback)
       "Read ROUTE with QUERY for ACTION and pass the result to CALLBACK.
Call FALLBACK if the request fails."
       (when (linked-p)
         (let ((progress
                (if (member
                     route '("/diff" "/commit-diff" "/compare-diff"))
                    "Fetching diff from PR..."
                  "Fetching PR details...")))
           (message "%s" progress)
           (omnigent-transport--request
            id "GET"
            (omnigent-transport--session-path
             id
             (concat
              "/resources/github"
              route
              "?pr_url="
              (url-hexify-string url)
              query))
            (lambda (status body)
              (when (equal (current-message) progress)
                (message nil))
              (when (linked-p)
                (unless (and (omnigent-transport-success-p status)
                             (listp body)
                             (funcall callback status body))
                  (if fallback
                      (funcall fallback)
                    (message "%s"
                             (omnigent-transport-error-message
                              action status body))))))))))
      (show-diff
       (route query target action)
       "Read the patch at ROUTE and QUERY for ACTION and display TARGET."
       (request
        route query action
        (lambda (status body)
          (let ((patch (alist-get 'patch body)))
            (when (stringp patch)
              (let ((base (alist-get 'base_sha body))
                    (head (alist-get 'head_sha body)))
                (if (and (equal route "/diff")
                         (stringp base)
                         (not (string-empty-p base))
                         (stringp head)
                         (not (string-empty-p head)))
                    (omnigent--diff-result id target status patch
                                           (list url base head))
                  (omnigent--diff-result id target status patch)))
              t))))))
     (if commit
         (request
          "" nil "Fetch PR head"
          (lambda (_status body)
            (when-let* ((pr (alist-get 'pr body))
                        (head (alist-get 'head_sha pr)))
              (request
               "/commits"
               (concat "&head_sha=" (url-hexify-string head))
               "Fetch PR commits"
               (lambda (_status body)
                 (let ((commits (alist-get 'data body)))
                   (when (vectorp commits)
                     (when-let* ((sha
                                  (omnigent-session--read-pr-commit
                                   commits
                                   compare)))
                       (if compare
                           (show-diff
                            "/compare-diff"
                            (concat
                             "&head_sha="
                             (url-hexify-string head)
                             "&from_sha="
                             (url-hexify-string sha))
                            (concat
                             url "/compare/" sha ".." head)
                            "Fetch PR comparison")
                         (show-diff
                          "/commit-diff"
                          (concat
                           "&commit_sha=" (url-hexify-string sha))
                          (concat url "/commits/" sha)
                          "Fetch commit diff")))
                     t))))
              t)))
       (let ((show-unpinned
              (lambda ()
                (show-diff "/diff" nil url "Fetch PR diff"))))
         (request
          "" nil "Fetch PR revisions"
          (lambda (_status body)
            (let* ((pr (alist-get 'pr body))
                   (base (alist-get 'base_sha pr))
                   (head (alist-get 'head_sha pr)))
              (if (and (stringp base)
                       (not (string-empty-p base))
                       (stringp head)
                       (not (string-empty-p head)))
                  (show-diff
                   "/diff"
                   (concat
                    "&base_sha="
                    (url-hexify-string base)
                    "&head_sha="
                    (url-hexify-string head))
                   url "Fetch PR diff")
                (funcall show-unpinned)))
            t)
          show-unpinned))))))

(defun omnigent-diff--workspace (id &optional repository)
  "Display the working changes for session ID in REPOSITORY."
  (let* ((generation omnigent-transport--generation)
         (buffer (current-buffer))
         (progress "Fetching workspace diff...")
         (done
          (lambda (status result)
            (when (equal (current-message) progress)
              (message nil))
            (when (and (= generation omnigent-transport--generation)
                       (buffer-live-p buffer))
              (if (omnigent-transport-success-p status)
                  (omnigent--diff-result id :workspace status result
                                         nil
                                         repository)
                (message "%s"
                         (omnigent-transport-error-message
                          "Fetch workspace diff" status result)))))))
    (message "%s" progress)
    (if repository
        (omnigent-workspace--fetch-diff id done repository)
      (omnigent-workspace--fetch-diff id done))))

(defun omnigent-diff--read-workspace-commit (commits &optional base)
  "Read a commit from COMMITS and return its alist, or nil on quit.
When BASE is non-nil, offer the parent as the default comparison base.
Show each commit's message body as a completion annotation."
  (let* ((snapshot
          (and (alist-get 'workingCopy (car commits)) (car commits)))
         (choices
          (seq-map-indexed
           (lambda (commit index)
             (cons
              (format "[%d] %s %s"
                      index
                      (substring (alist-get 'object commit) 0 7)
                      (alist-get 'subject commit))
              commit))
           (reverse
            (if snapshot
                (cdr commits)
              commits))))
         (completion-extra-properties
          (list
           :annotation-function
           (lambda (choice)
             (when-let* ((body
                          (alist-get
                           'body (cdr (assoc choice choices))))
                         ((not (string-empty-p body))))
               (propertize (concat
                            "  " (car (split-string body "\n")))
                           'face 'completions-annotations))))))
    (when snapshot
      (push (cons
             (format "%s %s"
                     (substring (alist-get 'object snapshot) 0 7)
                     (alist-get 'subject snapshot))
             snapshot)
            choices))
    (when base
      (push '("Parent" (parent . t)) choices))
    (if choices
        (condition-case nil
            (cdr
             (assoc
              (if base
                  (completing-read
                   "Compare against: "
                   (omnigent-diff--commit-table choices)
                   nil
                   t
                   nil
                   nil
                   "Parent")
                (completing-read "Workspace commit: "
                                 (omnigent-diff--commit-table choices)
                                 nil
                                 t))
              choices))
          (quit
           nil))
      (message "No branch commits in this workspace")
      nil)))

(defun omnigent-diff--workspace-commit
    (id &optional choose-base repository)
  "Show a commit from REPOSITORY in session ID.
Prompt for a comparison base when CHOOSE-BASE is non-nil."
  (let ((generation omnigent-transport--generation)
        (progress "Fetching workspace commits..."))
    (cl-labels
     ((current-p
       ()
       "Return non-nil if the server connection is unchanged."
       (= generation omnigent-transport--generation))
      (fail
       (action status body)
       "Report a failed ACTION from STATUS and BODY."
       (message "%s"
                (omnigent-transport-error-message
                 action status body))))
     (message "%s" progress)
     (cl-labels
      ((pick
        (status commits)
        "Show a diff for a commit chosen from COMMITS."
        (when (equal (current-message) progress)
          (message nil))
        (when (current-p)
          (if (not (omnigent-transport-success-p status))
              (fail "Fetch workspace commits" status commits)
            (when-let* ((commit
                         (omnigent-diff--read-workspace-commit
                          commits))
                        (head (alist-get 'object commit))
                        (choice
                         (if choose-base
                             (omnigent-diff--read-workspace-commit
                              (seq-remove
                               (lambda
                                 (entry)
                                 (alist-get 'workingCopy entry))
                               commits)
                              t)
                           '((parent . t))))
                        ((current-p)))
              (if (alist-get 'workingCopy commit)
                  (uncommitted (alist-get 'object choice))
                (committed commit head choice))))))
       (uncommitted
        (selected)
        "Show the snapshot's changes since SELECTED, or since HEAD."
        (message "Fetching uncommitted changes...")
        (omnigent-workspace-snapshot-patch
         id selected
         (lambda (status patch)
           (when (current-p)
             (message nil)
             (if (omnigent-transport-success-p status)
                 (omnigent--diff-result
                  id
                  (concat
                   (when repository
                     (concat repository "/"))
                   "commit/"
                   (when selected
                     (concat (substring selected 0 7) ".."))
                   "uncommitted")
                  status patch)
               (fail "Fetch uncommitted changes" status patch))))
         repository))
       (committed
        (commit head choice)
        "Show COMMIT, whose name is HEAD, against CHOICE."
        (message "Fetching commit diff...")
        (let* ((selected (alist-get 'object choice))
               (target
                (concat
                 (when repository
                   (concat repository "/"))
                 "commit/"
                 (when selected
                   (concat (substring selected 0 7) ".."))
                 (substring head 0 7)))
               (show
                (lambda (status base)
                  (cond
                   ((not (current-p)))
                   ((not (omnigent-transport-success-p status))
                    (fail
                     (format "Resolve parent of %.7s" head)
                     status
                     base))
                   (t
                    (omnigent-workspace-comparison-patch
                     id base head
                     (lambda (status patch)
                       (when (current-p)
                         (message nil)
                         (if (omnigent-transport-success-p status)
                             (omnigent--diff-result
                              id target status patch)
                           (fail
                            (format "Fetch commit diff %.7s..%.7s"
                                    base head)
                            status patch))))
                     repository))))))
          (if selected
              (funcall show 200 selected)
            (omnigent-workspace-commit-base
             id commit show repository)))))
      (omnigent-workspace-snapshots-p
       id
       (lambda (snapshots)
         (when (current-p)
           (omnigent-workspace-branch-commits
            id #'pick repository snapshots))))))))

(provide 'omnigent-diff)
;;; omnigent-diff.el ends here
