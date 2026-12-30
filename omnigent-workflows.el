;;; omnigent-workflows.el --- Saved workflows -*- lexical-binding: t; -*-

;;; Code:
(require 'omnigent-transport)
(require 'tabulated-list)
(require 'outline)

(defvar omnigent-workflow--cache nil)
(defvar-local omnigent-workflow--owner nil)
(defvar-local omnigent-workflow--item nil)
(defvar-local omnigent-workflow--items nil)
(defvar-local omnigent-workflow--sharing nil)
(defvar-local omnigent-workflow--list nil)
(defvar-local omnigent-workflow--busy nil)
(defvar-local omnigent-workflow--detail nil)
(defvar-local omnigent-workflow--summary nil)
(defvar-local omnigent-workflow--name nil)
(defvar-local omnigent-workflow--highlight nil)
(defvar-local omnigent-workflow--source nil)
(defvar-local omnigent-workflow--step nil)
(defvar-local omnigent-workflow--steps nil)

(defun omnigent-workflow--account ()
  "Identify the current server and credentials without storing the token."
  (list
   omnigent-server-url omnigent-transport--generation
   (secure-hash
    'sha256 (prin1-to-string (omnigent-transport--request-headers)))))

(defun omnigent-workflow--request
    (method suffix done &optional data failed)
  "Send METHOD and DATA to workflow SUFFIX and call DONE in this buffer.
A nil SUFFIX requests server capabilities.  Call FAILED on HTTP errors."
  (let ((buffer (current-buffer))
        (owner (omnigent-workflow--account)))
    (when (and omnigent-workflow--owner
               (not (equal owner omnigent-workflow--owner)))
      (user-error "Reopen workflows for the current account"))
    (when omnigent-workflow--busy
      (user-error "Workflow request in progress"))
    (setq omnigent-workflow--busy t)
    (omnigent-transport-request
     method
     (if suffix
         (concat "/v1/workflows" suffix)
       "/v1/info")
     (lambda (status body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq omnigent-workflow--busy nil)
           (when omnigent-workflow--detail
             (setq buffer-read-only nil))
           (cond
            ((not (equal owner (omnigent-workflow--account)))
             (message "Workflow account changed"))
            ((omnigent-transport-success-p status)
             (funcall done body))
            (t
             (message "%s"
                      (omnigent-transport-error-message
                       "Workflows" status body))
             (when failed
               (funcall failed)))))))
     data)))

(defun omnigent-workflow--pages
    (path done &optional cursor previous failed)
  "Pass PREVIOUS and new PATH rows after CURSOR to DONE or call FAILED."
  (omnigent-workflow--request "GET"
                              (concat
                               path
                               (when cursor
                                 (concat
                                  (if (string-suffix-p "/runs" path)
                                      "?before="
                                    "?after=")
                                  (url-hexify-string cursor))))
                              (lambda (body)
                                (let ((rows
                                       (nconc
                                        previous
                                        (append
                                         (or (alist-get 'data body)
                                             (alist-get
                                              'permissions body))
                                         nil)))
                                      (next
                                       (alist-get 'next_cursor body)))
                                  (if next
                                      (omnigent-workflow--pages
                                       path done
                                       next rows failed)
                                    (funcall done rows))))
                              nil failed))

(defun omnigent-workflow--load (done)
  "Deliver personal and shared definitions to DONE for the current account."
  (setq omnigent-workflow--sharing nil)
  (omnigent-workflow--pages
   ""
   (lambda (owned)
     (let* ((finish
             (lambda (items)
               (setq omnigent-workflow--cache
                     (cons (omnigent-workflow--account) items))
               (funcall done items)))
            (personal (lambda () (funcall finish owned))))
       (omnigent-workflow--request "GET" nil
                                   (lambda (info)
                                     (setq omnigent-workflow--sharing
                                           (eq
                                            t
                                            (alist-get
                                             'workflow_sharing info)))
                                     (if omnigent-workflow--sharing
                                         (omnigent-workflow--pages
                                          "/shared"
                                          (lambda (shared)
                                            (funcall
                                             finish
                                             (append owned shared)))
                                          nil nil personal)
                                       (funcall personal)))
                                   nil personal)))))

(defun omnigent-workflow--viewer-p (item)
  "Return non-nil when ITEM belongs to someone else."
  (equal (alist-get 'viewer_role item) "viewer"))

(defun omnigent-workflow--current ()
  "Return the selected definition or list summary."
  (or omnigent-workflow--item
      (when-let* ((id (tabulated-list-get-id)))
        (cl-find
         id
         omnigent-workflow--items
         :key (lambda (item) (alist-get 'id item))
         :test #'equal))))

(defun omnigent-workflow--owned-p ()
  "Return non-nil when the selected workflow belongs to this account."
  (when-let* ((item (omnigent-workflow--current)))
    (not (omnigent-workflow--viewer-p item))))

(defun omnigent-workflow--shareable-p ()
  "Return non-nil when the owner can manage permissions here."
  (and omnigent-workflow--sharing
       (omnigent-workflow--owned-p)
       (eq t (alist-get 'shareable (omnigent-workflow--current)))))

(defun omnigent-workflow--permissions-path ()
  "Return the selected workflow's permissions path or explain the restriction."
  (unless (omnigent-workflow--owned-p)
    (user-error "Select a workflow you own"))
  (unless omnigent-workflow--sharing
    (user-error "Workflow sharing is unavailable"))
  (unless (omnigent-workflow--shareable-p)
    (user-error "Clone this workflow to share the copy"))
  (concat "/" (omnigent-workflow--id) "/permissions"))

(defun omnigent-workflow--rows (items)
  "Display ITEMS and retain the selected workflow."
  (setq omnigent-workflow--items items)
  (setq tabulated-list-entries
        (mapcar
         (lambda (item)
           (list
            (alist-get 'id item)
            (vector
             (alist-get 'name item)
             (cond
              ((assq 'steps item)
               (number-to-string (length (alist-get 'steps item))))
              ((eq t (alist-get 'is_draft item))
               "0")
              (t
               "?"))
             (if (omnigent-workflow--viewer-p item)
                 "Viewer"
               "Owner")
             (if (omnigent-workflow--viewer-p item)
                 (or (alist-get 'owner_display_name item) "")
               "Me")
             (format-time-string "%Y-%m-%d %H:%M"
                                 (alist-get 'updated_at item)))))
         items))
  (tabulated-list-print t))

(defun omnigent-workflow--id ()
  "Return the workflow ID in a list or detail buffer."
  (or (alist-get 'id omnigent-workflow--item)
      (tabulated-list-get-id)
      (user-error "Select a workflow")))

(defun omnigent-workflow--selected (action)
  "Load the selected workflow and pass it to ACTION."
  (omnigent-workflow--request
   "GET" (concat "/" (omnigent-workflow--id)) action))

(defun omnigent-workflow--section ()
  "Return the section key at point, including at the end of the buffer."
  (get-text-property
   (min (point) (max (point-min) (1- (point-max))))
   'omnigent-workflow-section))

(defun omnigent-workflow--highlight ()
  "Highlight only the workflow section containing point."
  (when-let* ((key (omnigent-workflow--section))
              (start
               (text-property-any
                (point-min)
                (point-max)
                'omnigent-workflow-section
                key)))
    (move-overlay
     omnigent-workflow--highlight start
     (next-single-property-change start 'omnigent-workflow-section
                                  nil (point-max)))))

(defun omnigent-workflow--section-text (key title text)
  "Insert a section with KEY, TITLE and TEXT."
  (let ((start (point)))
    (insert
     (propertize (concat "◆ " title "\n") 'face 'bold) text "\n")
    (put-text-property start (point) 'omnigent-workflow-section key)))

(defun omnigent-workflow--render (item &optional focus)
  "Display ITEM and restore the section identified by FOCUS."
  (let ((inhibit-read-only t)
        (key (or focus (omnigent-workflow--section)))
        (id (alist-get 'id item)))
    (setq
     omnigent-workflow--item item
     header-line-format
     (cond
      ((not id)
       "Local draft    Save the introduction to create the workflow")
      ((omnigent-workflow--viewer-p item)
       (format "Read only    Shared by %s"
               (alist-get 'owner_display_name item)))
      (t
       "RET Edit    M-RET Actions    g Refresh")))
    (erase-buffer)
    (omnigent-workflow--section-text
     'intro
     (concat "Introduction: " (or (alist-get 'name item) "Untitled"))
     (or (alist-get 'description item) ""))
    (mapc
     (lambda (step)
       (omnigent-workflow--section-text
        (alist-get 'id step) (alist-get 'name step)
        (concat
         (when (length> (alist-get 'depends_on step) 0)
           (concat
            "Depends on: "
            (string-join (append (alist-get 'depends_on step) nil)
                         ", ")
            "\n"))
         (or (alist-get 'goal step) ""))))
     (alist-get 'steps item))
    (when id
      (omnigent-workflow--section-text 'runs "Previous runs" ""))
    (goto-char (point-min))
    (when key
      (when-let* ((match
                   (text-property-search-forward
                    'omnigent-workflow-section
                    key #'equal)))
        (goto-char (prop-match-beginning match))))
    (omnigent-workflow--highlight)
    (set-buffer-modified-p
     (and (not id) (length> (alist-get 'steps item) 0)))
    (when id
      (when (buffer-live-p omnigent-workflow--list)
        (with-current-buffer omnigent-workflow--list
          (when-let* ((row (assoc id tabulated-list-entries)))
            (aset
             (cadr row)
             1
             (number-to-string (length (alist-get 'steps item))))
            (tabulated-list-print t))))
      (omnigent-workflow--pages
       (concat "/" id "/runs")
       (lambda (runs)
         (let ((inhibit-read-only t))
           (save-excursion
             (goto-char (point-max))
             (dolist (run runs)
               (let ((session (alist-get 'session_id run))
                     (title (alist-get 'title run)))
                 (insert-text-button (if (string-empty-p
                                          (or title ""))
                                         session
                                       title)
                                     'follow-link t 'action
                                     (lambda (_)
                                       (omnigent--open
                                        session title)))
                 (insert
                  "  " (or (alist-get 'session_status run) "") "\n")))
             (put-text-property
              (text-property-any
               (point-min)
               (point-max)
               'omnigent-workflow-section
               'runs)
              (point-max) 'omnigent-workflow-section 'runs))
           (set-buffer-modified-p nil)
           (omnigent-workflow--highlight)))))))

(defun omnigent-workflow--show (item)
  "Open ITEM in a detail window from the workflow list."
  (let ((list-buffer (current-buffer))
        (owner omnigent-workflow--owner)
        (id (alist-get 'id item)))
    (pop-to-buffer
     (if id
         (get-buffer-create
          (format "*Workflow %s: %s*" omnigent-server-url id))
       (generate-new-buffer "*New workflow*")))
    (omnigent-workflow-detail-mode)
    (setq
     omnigent-workflow--list list-buffer
     omnigent-workflow--owner owner)
    (omnigent-workflow--render item)))

(defun omnigent-workflow--refresh-list (buffer)
  "Refresh the workflow list BUFFER after a write."
  (setq omnigent-workflow--cache nil)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (omnigent-workflow--load #'omnigent-workflow--rows))))

(defun omnigent-workflow--describe ()
  "Show pending settings above the editable Markdown."
  (let ((step omnigent-workflow--step))
    (overlay-put
     omnigent-workflow--summary 'before-string
     (propertize
      (concat
       (format "Workflow     %s\n"
               (or omnigent-workflow--name "Untitled"))
       (if step
           (format
            "Step         %s\nID           %s\nPosition     %d of %d\nDepends on   %s\n"
            (alist-get 'name step)
            (alist-get 'id step)
            (1+ (cl-position step omnigent-workflow--steps))
            (length omnigent-workflow--steps)
            (string-join (append (alist-get 'depends_on step) nil)
                         ", "))
         (format "Steps        %d\n"
                 (length omnigent-workflow--steps)))
       (unless buffer-read-only
         (propertize
          (if step
              "Describe what this step should do and its expected result."
            (concat
             "Describe the workflow below. A numbered list does not create steps.\n"
             "Use Add step in the section menu. Set Dependencies in the step settings."))
          'face 'font-lock-comment-face))
       "\n──────────────────────────────────────────────────\n")
      'face 'shadow))))

(defun omnigent-workflow--draft (&optional placement)
  "Open the section at point, or insert a step at PLACEMENT."
  (let* ((detail (current-buffer))
         (source omnigent-workflow--item)
         (owner omnigent-workflow--owner)
         (steps (append (copy-tree (alist-get 'steps source) t) nil))
         (key (omnigent-workflow--section))
         (current
          (cl-find
           key
           steps
           :key (lambda (s) (alist-get 'id s))
           :test #'equal))
         (step current))
    (when placement
      (unless (and source (omnigent-workflow--owned-p))
        (user-error "Select a workflow you own"))
      (let* ((pos
              (if current
                  (+ (cl-position current steps)
                     (if (eq placement 'before)
                         0
                       1))
                (length steps)))
             (n (1+ (length steps))))
        (while (seq-some
                (lambda (s)
                  (equal (alist-get 'id s) (format "step-%d" n)))
                steps)
          (setq n (1+ n)))
        (setq step
              (list
               (cons 'id (format "step-%d" n))
               (cons 'name (format "Step %d" n))
               (cons 'goal "")
               (cons 'depends_on []))
              steps
              (append
               (seq-take steps pos) (list step) (nthcdr pos steps)))))
    (switch-to-buffer (generate-new-buffer "*Workflow section*"))
    (omnigent-workflow-edit-mode)
    (setq
     omnigent-workflow--detail detail
     omnigent-workflow--source source
     omnigent-workflow--owner owner
     omnigent-workflow--name (alist-get 'name source)
     omnigent-workflow--steps steps
     omnigent-workflow--step step)
    (insert
     (or (if step
             (alist-get 'goal step)
           (alist-get 'description source))
         ""))
    (goto-char (point-min))
    (setq
     buffer-read-only (omnigent-workflow--viewer-p source)
     omnigent-workflow--summary (make-overlay (point-min) (point-max) nil nil t))
    (set-buffer-modified-p nil)
    (omnigent-workflow--describe)))

(defun omnigent-workflow--discard-p ()
  "Confirm before discarding local workflow changes."
  (and (not (and omnigent-workflow--detail omnigent-workflow--busy))
       (or (not (buffer-modified-p))
           (yes-or-no-p "Discard workflow changes? "))))

(defun omnigent-workflow--close ()
  "Close the section editor and restore its detail buffer."
  (let ((detail omnigent-workflow--detail)
        (window (get-buffer-window)))
    (when (and (kill-buffer (current-buffer))
               (window-live-p window)
               (buffer-live-p detail))
      (set-window-buffer window detail)
      (when (eq window (selected-window))
        (set-buffer detail)))))

(defun omnigent-workflow--save (data focus)
  "Apply DATA and return to FOCUS in the detail view on success."
  (let* ((detail (or omnigent-workflow--detail (current-buffer)))
         (source
          (or omnigent-workflow--source omnigent-workflow--item))
         (id (alist-get 'id source))
         (path
          (if id
              (concat "/" id)
            ""))
         (done
          (lambda (item)
            (when omnigent-workflow--detail
              (set-buffer-modified-p nil)
              (omnigent-workflow--close))
            (with-current-buffer detail
              (when (alist-get 'id item)
                (unless id
                  (rename-buffer (format "*Workflow %s: %s*"
                                         omnigent-server-url
                                         (alist-get 'id item))
                                 t))
                (omnigent-workflow--refresh-list
                 omnigent-workflow--list))
              (omnigent-workflow--render item focus)))))
    (unless (and (buffer-live-p detail)
                 (equal
                  source
                  (buffer-local-value
                   'omnigent-workflow--item detail)))
      (user-error "Workflow changed or closed. Draft kept"))
    (cond
     (id
      (omnigent-workflow--request
       "GET" path
       (lambda (current)
         (if (equal current source)
             (progn
               (omnigent-workflow--request "PATCH" path done data)
               (when omnigent-workflow--detail
                 (setq buffer-read-only t)))
           (message "Workflow changed on the server. Draft kept.")))))
     ((assq 'steps data)
      (funcall done data))
     (t
      (omnigent-workflow--request "POST" path done
                                  (append
                                   data
                                   (list
                                    (cons
                                     'steps
                                     (vconcat
                                      (alist-get 'steps source))))))))
    (when (and omnigent-workflow--detail omnigent-workflow--busy)
      (setq buffer-read-only t))))

(defun omnigent-workflow--run-fields (item instructions)
  "Return session fields for ITEM with optional INSTRUCTIONS."
  (let* ((id (alist-get 'id item))
         (args
          (format "Run the saved workflow %S (ID %s). %s"
                  (alist-get 'name item)
                  id
                  instructions))
         (event
          `((type . "slash_command")
            (data
             .
             ((kind . "skill")
              (name . "workflow")
              (arguments . ,args))))))
    `((workflow_id . ,id) (initial_input . ,event))))

(provide 'omnigent-workflows)
;;; omnigent-workflows.el ends here
