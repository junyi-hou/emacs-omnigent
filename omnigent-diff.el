;;; omnigent-diff.el --- Server diff views -*- lexical-binding: t; -*-

;;; Commentary:
;; The side-by-side alignment and scrolling code comes from side-by-side-diff.el.

;;; Code:
(require 'ansi-color)
(require 'cl-lib)
(require 'diff-mode)
(require 'json)
(require 'url-util)
(require 'omnigent-sessions)
(require 'omnigent-transport)
(require 'omnigent-workspace)
(require 'seq)
(require 'subr-x)

(defvar-local omnigent-diff--peer nil
  "Other buffer in this side-by-side diff.")
(defvar omnigent-diff--syncing nil
  "Non-nil while synchronizing the diff windows.")

(cl-defstruct
 (omnigent-diff--hunk
  (:constructor omnigent-diff--hunk-create) (:copier nil))
 file header old-start new-start lines)

(defun omnigent-diff--parse-delta-line (line)
  "Parse one content LINE from delta output.
Return (TYPE . PROPERTIZED-CONTENT) or nil if LINE is not a content line.
The leading line-number gutter is stripped; ANSI escapes in the content
become text properties via `ansi-color-apply'."
  (let ((colored (ansi-color-apply line)))
    (when (string-match "│\\([-+ ]\\)\\(.*\\)$" colored)
      (let ((marker (aref (match-string 1 colored) 0))
            (content (match-string 2 colored)))
        (pcase marker
          (?- (cons 'removed content))
          (?+ (cons 'added content))
          (?\s (cons 'context content)))))))

(defun omnigent-diff--align (lines)
  "Align LINES into (LEFT . RIGHT) for side-by-side display.
Each element is (TYPE . CONTENT) where TYPE is context/removed/added/padding.
Consecutive removed/added runs are paired index-by-index; the shorter
side is padded so context lines stay vertically aligned."
  (let (left
        right
        rm-acc
        add-acc)
    (cl-flet
     ((flush
       () "Append the pending changed lines to both panes."
       (let* ((r (nreverse rm-acc))
              (a (nreverse add-acc)))
         (while (or r a)
           (let ((rl (pop r))
                 (al (pop a)))
             (push (cons
                    (if rl
                        'removed
                      'padding)
                    (or rl ""))
                   left)
             (push (cons
                    (if al
                        'added
                      'padding)
                    (or al ""))
                   right)))
         (setq
          rm-acc nil
          add-acc nil))))
     (dolist (cell lines)
       (pcase (car cell)
         ('context
          (flush)
          (push cell left)
          (push cell right))
         ('removed (push (cdr cell) rm-acc))
         ('added (push (cdr cell) add-acc))))
     (flush))
    (cons (nreverse left) (nreverse right))))

(defun omnigent-diff--sync-peer (&optional start)
  "Match the peer pane's point and scroll position to this pane.
Use START when Emacs reports a new window start during scrolling."
  (when (and (not omnigent-diff--syncing)
             omnigent-diff--peer
             (buffer-live-p omnigent-diff--peer))
    (let ((omnigent-diff--syncing t)
          (point-line (line-number-at-pos))
          (start-line (line-number-at-pos (or start (window-start))))
          (vscroll (window-vscroll nil t)))
      (dolist (win (get-buffer-window-list omnigent-diff--peer nil t))
        (with-selected-window win
          (goto-char (point-min))
          (forward-line (1- point-line))
          (let ((start
                 (save-excursion
                   (goto-char (point-min))
                   (forward-line (1- start-line))
                   (point))))
            (set-window-start win start t)
            (unless (= (window-vscroll win t) vscroll)
              (set-window-vscroll win vscroll t))))))))

(defvar-local omnigent-diff--revision nil
  "PR URL and immutable revisions for this diff.")
(defvar-local omnigent-diff--hunks nil
  "Hunks displayed in the current buffer pair.")
(defvar-local omnigent-diff--side nil
  "Source side displayed in this pane.")
(defvar-local omnigent-diff--comments nil
  "Saved review comments displayed by this buffer pair.")
(defvar-local omnigent--workspace-id nil
  "Session ID for the current diff buffer.")

(declare-function omnigent-diff-add-comment "omnigent" (begin end))
(declare-function omnigent-diff-attach-comments "omnigent" ())

(defvar omnigent-diff-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'omnigent-diff-add-comment)
    (define-key map (kbd "C-c C-a") #'omnigent-diff-attach-comments)
    map)
  "Keymap for reviewing side-by-side patches.")

(define-derived-mode omnigent-diff-mode special-mode "Omnigent Diff"
  "Display one pane of a server patch."
  (setq truncate-lines t)
  (add-hook 'post-command-hook #'omnigent-diff--sync-peer nil t)
  (add-hook 'window-scroll-functions #'omnigent-diff--scroll nil t)
  (add-hook 'window-configuration-change-hook #'omnigent-diff--resize
            nil
            t))

(defun omnigent-diff--scroll (window start)
  "Synchronize the other pane after WINDOW scrolls."
  (when (eq window (selected-window))
    (omnigent-diff--sync-peer start)))

(defun omnigent-diff--width (left right)
  "Return the comment width shared by LEFT and RIGHT."
  (apply #'min
         (mapcar
          (lambda (buffer)
            (if-let* ((window (get-buffer-window buffer)))
                (max 10 (1- (window-body-width window)))
              36))
          (list left right))))

(defun omnigent-diff--resize ()
  "Reflow the current review comments when a pane changes width."
  (when (and omnigent-diff--comments
             (get-buffer-window (current-buffer))
             (buffer-live-p omnigent-diff--peer)
             (get-buffer-window omnigent-diff--peer)
             (not
              (eql
               omnigent-diff--comment-width
               (omnigent-diff--width
                (current-buffer) omnigent-diff--peer))))
    (omnigent-diff--update-comments
     (current-buffer) omnigent-diff--comments)))

(defun omnigent-diff--parse (patch)
  "Read text hunks and source coordinates from unified PATCH."
  (let (left
        right
        hunk
        hunks
        (old-count 0)
        (new-count 0))
    (catch 'unsupported
      (dolist (line (split-string patch "\n"))
        (cond
         ((or (> old-count 0) (> new-count 0))
          (unless (string-prefix-p "\\" line)
            (let ((type
                   (pcase (and (not (string-empty-p line))
                               (aref line 0))
                     (?- 'removed)
                     (?+ 'added)
                     (?\s 'context))))
              (unless type
                (throw 'unsupported nil))
              (unless (eq type 'added)
                (cl-decf old-count))
              (unless (eq type 'removed)
                (cl-decf new-count))
              (when (or (< old-count 0) (< new-count 0))
                (throw 'unsupported nil))
              (push (cons type (substring line 1))
                    (omnigent-diff--hunk-lines hunk)))))
         ((or (string-prefix-p "GIT binary patch" line)
              (string-prefix-p "Binary files " line)
              (string-prefix-p "@@@" line)
              (string-prefix-p "rename from " line)
              (string-prefix-p "rename to " line))
          (throw 'unsupported nil))
         ((string-prefix-p "diff --git " line)
          (setq
           left nil
           right nil))
         ((string-prefix-p "--- \"" line)
          (throw 'unsupported nil))
         ((string-prefix-p "+++ \"" line)
          (throw 'unsupported nil))
         ((string-match "\\`--- a/\\(.+?\\)\\(?:\t.*\\)?\\'" line)
          (setq left (match-string 1 line)))
         ((string-match
           "\\`[+][+][+] b/\\(.+?\\)\\(?:\t.*\\)?\\'" line)
          (setq right (match-string 1 line)))
         ((string-match
           "\\`@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? +[+]\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"
           line)
          (unless (or left right)
            (throw 'unsupported nil))
          (setq
           old-count (string-to-number (or (match-string 2 line) "1"))
           new-count (string-to-number (or (match-string 4 line) "1"))
           hunk
           (omnigent-diff--hunk-create
            :file (or right left)
            :header line
            :old-start
            (string-to-number (match-string 1 line))
            :new-start
            (string-to-number (match-string 3 line))))
          (push hunk hunks))))
      (when (and (= old-count 0) (= new-count 0))
        (dolist (item hunks)
          (setf (omnigent-diff--hunk-lines item)
                (nreverse (omnigent-diff--hunk-lines item))))
        (nreverse hunks)))))

(defun omnigent-diff--highlight (patch hunks)
  "Apply delta faces to PATCH HUNKS when delta preserves source lines."
  (when-let* ((delta (executable-find "delta"))
              (colored
               (with-temp-buffer
                 (insert patch)
                 (when (eq
                        0
                        (ignore-errors
                          (call-process-region
                           (point-min)
                           (point-max)
                           delta
                           t
                           '(t nil)
                           nil
                           "--paging=never"
                           "--true-color=always"
                           "--no-gitconfig"
                           "--file-style=raw"
                           "--hunk-header-style=raw"
                           "--keep-plus-minus-markers"
                           "--line-numbers")))
                   (delq
                    nil
                    (mapcar
                     #'omnigent-diff--parse-delta-line
                     (split-string (buffer-string) "\n")))))))
    (let ((raw
           (apply #'append
                  (mapcar #'omnigent-diff--hunk-lines hunks))))
      (when (equal raw colored)
        (seq-do
         (lambda (source)
           (setcdr source (cdar colored))
           (setq colored (cdr colored)))
         raw)))))

(defun omnigent-diff--insert (buffer file hunk number cell)
  "Insert CELL at source line NUMBER in FILE and HUNK into BUFFER."
  (with-current-buffer buffer
    (let ((inhibit-read-only t)
          (start (point))
          (type (car cell))
          (body (cdr cell)))
      (insert
       (if (or (text-property-not-all 0 (length body) 'face nil body)
               (text-property-not-all
                0 (length body) 'font-lock-face nil
                body))
           body
         (propertize body
                     'face
                     (pcase type
                       ('added 'diff-added)
                       ('removed 'diff-removed)
                       (_ 'diff-context))))
       "\n")
      (unless (eq type 'padding)
        (add-text-properties
         start (point)
         (list
          'omnigent-diff-file
          file
          'omnigent-diff-hunk
          hunk
          'omnigent-diff-line
          number))))))

(defvar-local omnigent-diff--editor-save nil
  "Function that saves this comment editor's draft.")
(defvar-local omnigent-diff--editor-pending nil
  "Non-nil while the current comment draft is saving.")
(defvar-local omnigent-diff--comment-width nil
  "Width used to wrap review comments in the current diff.")

(defun omnigent-diff--revision-from-anchor (anchor)
  "Return the PR URL and revision pair recorded in ANCHOR."
  (mapcar
   (lambda (key) (alist-get key anchor)) '(pr_url base_sha head_sha)))

(defun omnigent-diff--range (begin end)
  "Return the path and anchor for the active region from BEGIN to END."
  (unless (and omnigent-diff--revision (use-region-p) (< begin end))
    (user-error
     "Select lines in a full PR diff with known revisions"))
  (let* ((file (get-text-property begin 'omnigent-diff-file))
         (hunk (get-text-property begin 'omnigent-diff-hunk))
         (first (get-text-property begin 'omnigent-diff-line))
         (last (get-text-property (1- end) 'omnigent-diff-line)))
    (unless (and file
                 first last
                 (save-excursion
                   (goto-char begin)
                   (let ((expected first)
                         (valid t))
                     (while (and valid (< (point) end))
                       (unless (get-text-property
                                (point) 'omnigent-diff-comment-row)
                         (setq valid
                               (and (eq
                                     hunk
                                     (get-text-property
                                      (point) 'omnigent-diff-hunk))
                                    (equal
                                     expected
                                     (get-text-property
                                      (point) 'omnigent-diff-line))))
                         (cl-incf expected))
                       (forward-line 1))
                     valid)))
      (user-error
       "Select contiguous source lines on one side of one hunk"))
    (pcase-let ((`(,url ,base ,head) omnigent-diff--revision))
      (cons
       file
       `((pr_url . ,url)
         (base_sha . ,base)
         (head_sha . ,head)
         (side . ,omnigent-diff--side)
         (line . ,last)
         ,@
         (unless (= first last)
           `((start_line . ,first))))))))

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

(defun omnigent-diff--matching-comments
    (file side line revision comments)
  "Return COMMENTS for FILE, SIDE, LINE and REVISION."
  (seq-filter
   (lambda (comment)
     (let ((anchor (alist-get 'anchor_metadata comment)))
       (and (equal file (alist-get 'path comment))
            (equal side (alist-get 'side anchor))
            (equal line (alist-get 'line anchor))
            (equal
             revision (omnigent-diff--revision-from-anchor anchor)))))
   comments))

(defun omnigent-diff--comment-lines (comments width)
  "Return display rows for COMMENTS wrapped to WIDTH."
  (with-temp-buffer
    (let ((fill-column width))
      (dolist (comment comments)
        (let ((start (point)))
          (insert "Review: " (string-trim (alist-get 'body comment)))
          (fill-region start (point))
          (goto-char (point-max))
          (insert "\n"))))
    (butlast (split-string (buffer-string) "\n" nil))))

(defun omnigent-diff--insert-comments (left right file old new width)
  "Insert paired review rows for FILE at OLD and NEW in LEFT and RIGHT.
Wrap comment text to WIDTH columns."
  (let ((lines
         (seq-mapn (lambda (buffer number)
                     (with-current-buffer buffer
                       (when-let* ((comments
                                    (and
                                     number
                                     (omnigent-diff--matching-comments
                                      file
                                      omnigent-diff--side
                                      number
                                      omnigent-diff--revision
                                      omnigent-diff--comments))))
                         (omnigent-diff--comment-lines
                          comments width))))
                   (list left right)
                   (list old new))))
    (while (or (car lines) (cadr lines))
      (seq-mapn (lambda (buffer rows)
                  (with-current-buffer buffer
                    (let ((inhibit-read-only t))
                      (insert
                       (propertize (concat (car rows) "\n")
                                   'face
                                   'font-lock-comment-face
                                   'omnigent-diff-comment-row
                                   t)))))
                (list left right)
                lines)
      (setq lines (mapcar #'cdr lines)))))

(defun omnigent-diff--update-comments (buffer comments)
  "Display COMMENTS in BUFFER and its peer, keeping the selected source line."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and omnigent-diff--revision
                 (buffer-live-p omnigent-diff--peer))
        (let* ((file (get-text-property (point) 'omnigent-diff-file))
               (line (get-text-property (point) 'omnigent-diff-line))
               (peer omnigent-diff--peer)
               (first
                (if (equal omnigent-diff--side "LEFT")
                    buffer
                  peer))
               (second
                (if (eq first buffer)
                    peer
                  buffer))
               (hunks omnigent-diff--hunks))
          (dolist (pane (list first second))
            (with-current-buffer pane
              (setq omnigent-diff--comments comments)))
          (omnigent-diff--render first second hunks)
          (when line
            (omnigent-diff--goto-line file line))
          (when (eq buffer (window-buffer (selected-window)))
            (omnigent-diff--sync-peer)))))))

(defun omnigent-diff--goto-line (file line)
  "Move point to source LINE in FILE in the current pane."
  (let ((position (point-min)))
    (while (and (< position (point-max))
                (not
                 (and (equal
                       file
                       (get-text-property
                        position 'omnigent-diff-file))
                      (equal
                       line
                       (get-text-property
                        position 'omnigent-diff-line)))))
      (setq position
            (next-single-property-change position 'omnigent-diff-line
                                         nil
                                         (point-max))))
    (when (< position (point-max))
      (goto-char position)
      t)))

(defun omnigent-diff--visit (id comment)
  "Visit the immutable diff anchor for COMMENT from session ID."
  (let* ((anchor (alist-get 'anchor_metadata comment))
         (revision (omnigent-diff--revision-from-anchor anchor))
         (side (alist-get 'side anchor))
         (navigate
          (lambda ()
            (when-let* ((pane
                         (get-buffer
                          (omnigent-diff--pane-name
                           id (car revision) side revision))))
              (pop-to-buffer pane)
              (unless (omnigent-diff--goto-line
                       (alist-get 'path comment)
                       (alist-get 'line anchor))
                (message
                 "This patch does not contain the comment's line"))
              t))))
    (unless (funcall navigate)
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
         (if (and (omnigent-transport-success-p status)
                  (equal
                   (cdr revision)
                   (list
                    (alist-get 'base_sha body)
                    (alist-get 'head_sha body)))
                  (stringp (alist-get 'patch body)))
             (progn
               (omnigent--diff-result
                id (car revision) status (alist-get 'patch body)
                revision)
               (unless (funcall navigate)
                 (message
                  "Widen the window to open the comment's side of the diff")))
           (message
            "Could not open the comment's original PR revision")))))))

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

(defun omnigent-diff--render (left right hunks)
  "Draw aligned HUNKS into LEFT and RIGHT."
  (dolist (buffer (list left right))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer))))
  (let ((width (omnigent-diff--width left right))
        previous-file)
    (dolist (buffer (list left right))
      (with-current-buffer buffer
        (setq omnigent-diff--comment-width width)))
    (dolist (hunk hunks)
      (let* ((file (omnigent-diff--hunk-file hunk))
             (rows
              (omnigent-diff--align (omnigent-diff--hunk-lines hunk)))
             (old (omnigent-diff--hunk-old-start hunk))
             (new (omnigent-diff--hunk-new-start hunk)))
        (dolist (buffer (list left right))
          (with-current-buffer buffer
            (let ((inhibit-read-only t))
              (unless (equal file previous-file)
                (insert
                 (propertize file 'face 'diff-file-header) "\n"))
              (insert
               (propertize (omnigent-diff--hunk-header hunk)
                           'face
                           'diff-hunk-header)
               "\n"))))
        (setq previous-file file)
        (seq-mapn (lambda (before after)
                    (omnigent-diff--insert left file hunk old before)
                    (omnigent-diff--insert right file hunk new after)
                    (when (or (buffer-local-value
                               'omnigent-diff--comments left)
                              (buffer-local-value
                               'omnigent-diff--comments right))
                      (omnigent-diff--insert-comments
                       left right file
                       (unless (eq (car before) 'padding)
                         old)
                       (unless (eq (car after) 'padding)
                         new)
                       width))
                    (unless (eq (car before) 'padding)
                      (cl-incf old))
                    (unless (eq (car after) 'padding)
                      (cl-incf new)))
                  (car rows)
                  (cdr rows))))))

(defun omnigent-diff--pane-name (id target side revision)
  "Return the buffer name for ID, TARGET, SIDE and REVISION."
  (format "*omnigent-diff: %s:%s%s (%s)*"
          id target
          (if revision
              (format "@%s..%s" (nth 1 revision) (nth 2 revision))
            "")
          (if (equal side "LEFT")
              "old"
            "new")))

(defun omnigent-diff--split-windows ()
  "Reuse visible diff panes or split a suitable window in this frame."
  (let* ((selected (selected-window))
         (window
          (if (or (window-dedicated-p selected)
                  (< (window-body-width selected) 80))
              (get-largest-window)
            selected))
         (buffer (and window (window-buffer window)))
         (peer
          (and buffer
               (buffer-local-value 'omnigent-diff--peer buffer)))
         (peer-window
          (and (buffer-live-p peer) (get-buffer-window peer))))
    (cond
     ((and peer-window
           (not (window-dedicated-p window))
           (not (window-dedicated-p peer-window)))
      (if (equal
           "LEFT" (buffer-local-value 'omnigent-diff--side buffer))
          (cons window peer-window)
        (cons peer-window window)))
     ((and window
           (not (window-dedicated-p window))
           (>= (window-body-width window) 80)
           (>= (window-total-width window) (* 2 window-min-width)))
      (when-let* ((right
                   (ignore-errors
                     (split-window window nil 'right))))
        (cons window right))))))

(defun omnigent-diff--display-split (id target patch revision)
  "Display PATCH for ID and TARGET in two panes, with optional REVISION."
  (let* ((left-name
          (omnigent-diff--pane-name id target "LEFT" revision))
         (right-name
          (omnigent-diff--pane-name id target "RIGHT" revision))
         (left-window (get-buffer-window left-name))
         (right-window (get-buffer-window right-name)))
    (if (and revision left-window right-window)
        (progn
          (select-window right-window)
          (window-buffer right-window))
      (when-let* ((hunks (omnigent-diff--parse patch))
                  (windows
                   (if (and left-window right-window)
                       (cons left-window right-window)
                     (omnigent-diff--split-windows)))
                  (left-window (car windows))
                  (right-window (cdr windows)))
        (omnigent-diff--highlight patch hunks)
        (let ((left (get-buffer-create left-name))
              (right (get-buffer-create right-name)))
          (seq-mapn (lambda (buffer peer side)
                      (with-current-buffer buffer
                        (omnigent-diff-mode)
                        (setq
                         default-directory (expand-file-name "~/" "/")
                         omnigent--workspace-id id
                         omnigent-diff--peer peer
                         omnigent-diff--hunks hunks
                         omnigent-diff--side side
                         omnigent-diff--revision revision)))
                    (list left right)
                    (list right left) '("LEFT" "RIGHT"))
          (set-window-buffer left-window left)
          (set-window-buffer right-window right)
          (omnigent-diff--render left right hunks)
          (dolist (window (list left-window right-window))
            (set-window-point window 1)
            (set-window-start window 1))
          (select-window right-window)
          (when revision
            (omnigent-diff--review-supported
             (lambda ()
               (omnigent-diff--list-comments
                id (car revision)
                (lambda (comments)
                  (when (buffer-live-p right)
                    (omnigent-diff--update-comments
                     right
                     (seq-uniq
                      (append
                       (buffer-local-value
                        'omnigent-diff--comments right)
                       comments)
                      (lambda (a b)
                        (equal
                         (alist-get 'id a) (alist-get 'id b)))))))))))
          right)))))

(defun omnigent--diff-result
    (id target status diff &optional revision)
  "Display successful DIFF for ID and TARGET, a PR URL or `:workspace', with optional REVISION."
  (when (omnigent-transport-success-p status)
    (if (string-empty-p diff)
        (message "No diff available for %s"
                 (if (eq target :workspace)
                     "this workspace"
                   target))
      (or (and (stringp target)
               (omnigent-diff--display-split id target diff revision))
          (let ((buffer
                 (get-buffer-create
                  (format "*omnigent-diff: %s:%s*"
                          id
                          (if (eq target :workspace)
                              "workspace"
                            target)))))
            (with-current-buffer buffer
              (setq default-directory (expand-file-name "~/" "/"))
              (let ((inhibit-read-only t))
                (erase-buffer)
                (insert diff)
                (diff-mode)
                (setq
                 omnigent--workspace-id id
                 buffer-read-only t)
                (goto-char (point-min))))
            (pop-to-buffer buffer))))))

(defun omnigent-session--read-pr-commit (commits &optional compare)
  "Read a commit from COMMITS and return its full SHA, or nil on quit.
When COMPARE is non-nil, prompt for a base and label related PRs."
  (let ((choices
         (mapcar
          (lambda (commit)
            (let ((sha (alist-get 'sha commit)))
              (cons
               (format "%s %s%s"
                       (substring sha 0 7) (alist-get 'title commit)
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
                               choices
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
            (when (linked-p)
              (unless (and (omnigent-transport-success-p status)
                           (listp body)
                           (funcall callback status body))
                (if fallback
                    (funcall fallback)
                  (message "%s"
                           (omnigent-transport-error-message
                            action status body)))))))))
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

(defun omnigent-diff--workspace (id)
  "Fetch the workspace diff for session ID and display it in a buffer."
  (let ((generation omnigent-transport--generation)
        (buffer (current-buffer)))
    (omnigent-workspace--fetch-diff
     id
     (lambda (status result)
       (when (and (= generation omnigent-transport--generation)
                  (buffer-live-p buffer))
         (if (omnigent-transport-success-p status)
             (omnigent--diff-result id :workspace status result)
           (message "%s"
                    (omnigent-transport-error-message
                     "Fetch workspace diff" status result))))))))

(provide 'omnigent-diff)
;;; omnigent-diff.el ends here
