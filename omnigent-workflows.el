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
(defvar-local omnigent-workflow--build nil)
(defvar-local omnigent-workflow--source nil)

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
           (when omnigent-workflow--build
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

(defun omnigent-workflow--render (item)
  "Display ITEM with foldable steps and links to previous sessions."
  (let ((inhibit-read-only t))
    (setq omnigent-workflow--item item)
    (when (buffer-live-p omnigent-workflow--list)
      (with-current-buffer omnigent-workflow--list
        (when-let* ((row
                     (assoc
                      (alist-get 'id item) tabulated-list-entries)))
          (aset
           (cadr row)
           1
           (number-to-string (length (alist-get 'steps item))))
          (tabulated-list-print t))))
    (erase-buffer)
    (insert
     (alist-get 'name item)
     (if (omnigent-workflow--viewer-p item)
         (format "  (Viewer, shared by %s)"
                 (or (alist-get 'owner_display_name item) "unknown"))
       "")
     "\n\n" (or (alist-get 'description item) "") "\n")
    (mapc
     (lambda (step)
       (insert
        "\n* " (alist-get 'name step) " [" (alist-get 'id step) "]\n")
       (when (length> (alist-get 'depends_on step) 0)
         (insert
          "Depends on: "
          (string-join (append (alist-get 'depends_on step) nil)
                       ", ")
          "\n"))
       (insert (or (alist-get 'goal step) "") "\n"))
     (alist-get 'steps item))
    (insert "\n* Previous runs\n")
    (goto-char (point-min)))
  (omnigent-workflow--pages
   (concat "/" (alist-get 'id item) "/runs")
   (lambda (runs)
     (let ((inhibit-read-only t))
       (save-excursion
         (goto-char (point-max))
         (dolist (run runs)
           (let ((id (alist-get 'session_id run))
                 (title (alist-get 'title run)))
             (insert-text-button (if (string-empty-p (or title ""))
                                     id
                                   title)
                                 'follow-link t 'action
                                 (lambda (_)
                                   (omnigent--open id title)))
             (insert
              "  "
              (or (alist-get 'session_status run) "")
              "\n"))))))))

(defun omnigent-workflow--refresh-buffers (list-buffer id)
  "Refresh LIST-BUFFER and any open detail for ID after a write."
  (setq omnigent-workflow--cache nil)
  (when (buffer-live-p list-buffer)
    (with-current-buffer list-buffer
      (omnigent-workflow--load #'omnigent-workflow--rows)))
  (when id
    (dolist (buffer (buffer-list))
      (when (and (eq
                  list-buffer
                  (buffer-local-value
                   'omnigent-workflow--list buffer))
                 (equal
                  id
                  (alist-get
                   'id
                   (buffer-local-value
                    'omnigent-workflow--item buffer))))
        (with-current-buffer buffer
          (when (derived-mode-p 'omnigent-workflow-detail-mode)
            (omnigent-workflow--selected
             #'omnigent-workflow--render)))))))

(defun omnigent-workflow--draft (label text original hint build)
  "Show HINT above TEXT under LABEL.  Use BUILD to update ORIGINAL."
  (let ((list-buffer (or omnigent-workflow--list (current-buffer)))
        (owner omnigent-workflow--owner))
    (pop-to-buffer
     (generate-new-buffer (format "*Workflow: %s*" label)))
    (omnigent-workflow-edit-mode)
    (setq
     omnigent-workflow--list list-buffer
     omnigent-workflow--owner owner
     omnigent-workflow--source original
     omnigent-workflow--build build)
    (insert text)
    (overlay-put (make-overlay (point-min) (point-min))
                 'before-string
                 (propertize hint 'face 'font-lock-comment-face))
    (goto-char (point-min))
    (set-buffer-modified-p nil)))

(defun omnigent-workflow--save (data &optional original)
  "Write DATA after checking ORIGINAL or the draft source for changes."
  (let* ((source (or original omnigent-workflow--source))
         (id (alist-get 'id source))
         (path
          (if id
              (concat "/" id)
            ""))
         (write
          (lambda ()
            (omnigent-workflow--request
             (if id
                 "PATCH"
               "POST")
             path
             (lambda (result)
               (let ((list-buffer
                      (or omnigent-workflow--list (current-buffer))))
                 (when omnigent-workflow--build
                   (set-buffer-modified-p nil)
                   (kill-buffer))
                 (omnigent-workflow--refresh-buffers
                  list-buffer (alist-get 'id result))))
             data)
            (when omnigent-workflow--build
              (setq buffer-read-only t)))))
    (if (not id)
        (funcall write)
      (omnigent-workflow--request
       "GET" path
       (lambda (current)
         (if (equal source current)
             (funcall write)
           (message "Workflow changed on the server. Draft kept."))))
      (when omnigent-workflow--build
        (setq buffer-read-only t)))))

(defun omnigent-workflow--steps (item action)
  "Prepare a draft for step ACTION on ITEM."
  (let* ((steps (append (copy-tree (alist-get 'steps item) t) nil))
         (ids (mapcar (lambda (step) (alist-get 'id step)) steps))
         (add (equal action "Add step"))
         (id
          (if add
              (read-string "New step ID: ")
            (completing-read "Step ID: " ids nil t)))
         (step
          (if add
              (list
               (cons 'id id)
               (cons 'name nil)
               (cons 'goal nil)
               (cons 'depends_on []))
            (cl-find
             id
             steps
             :key (lambda (s) (alist-get 'id s))
             :test #'equal))))
    (when (and add (member id ids))
      (user-error "Step ID already exists"))
    (unless step
      (user-error "Select a step"))
    (pcase action
      ("Add step" (setq steps (append steps (list step))))
      ("Remove step"
       (setq steps (delq step steps))
       (dolist (other steps)
         (setf (alist-get 'depends_on other)
               (vconcat
                (remove
                 id (append (alist-get 'depends_on other) nil))))))
      ("Move step"
       (let ((position (read-number "New position (first is 1): ")))
         (unless (and (integerp position)
                      (<= 1 position (length steps)))
           (user-error "Invalid step position"))
         (setq steps (delq step steps))
         (setq steps
               (append
                (seq-take steps (1- position))
                (list step)
                (nthcdr (1- position) steps)))))
      ("Dependencies"
       (setf (alist-get 'depends_on step)
             (vconcat
              (completing-read-multiple
               "Depends on (IDs): " (remove id ids)
               nil t
               (string-join (append (alist-get 'depends_on step) nil)
                            ","))))))
    (if (member action '("Add step" "Edit step"))
        (let ((name
               (read-string "Step name: " (alist-get 'name step))))
          (omnigent-workflow--draft
           name (or (alist-get 'goal step) "") item
           "Describe what this step should do and its expected result.\n"
           (lambda (text)
             (setf
              (alist-get 'name step) name
              (alist-get 'goal step) text)
             (list (cons 'steps (vconcat steps))))))
      (when (yes-or-no-p (format "Save %s for %s? " action id))
        (omnigent-workflow--save (list (cons 'steps (vconcat steps)))
                                 item)))))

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
