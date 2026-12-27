;;; omnigent-automations.el --- Scheduled prompts and runs -*- lexical-binding: t; -*-

;;; Code:

(require 'omnigent-transport)
(require 'tabulated-list)
(require 'seq)
(require 'subr-x)

(defface omnigent-automation-running
  '((t :inherit font-lock-keyword-face))
  "Active automation runs."
  :group 'omnigent)
(defface omnigent-automation-succeeded '((t :inherit success))
  "Successful automation runs."
  :group 'omnigent)
(defface omnigent-automation-failed '((t :inherit error))
  "Failed automation runs."
  :group 'omnigent)
(defface omnigent-automation-inactive '((t :inherit shadow))
  "Inactive automations and skipped runs."
  :group 'omnigent)

(defconst omnigent-automations--path "/v1/scheduled-tasks")
(defvar-local omnigent-automations--server nil)
(defvar-local omnigent-automations--info nil)
(defvar-local omnigent-automations--selection nil)
(defvar-local omnigent-automations--tasks nil)
(defvar-local omnigent-automations--refresh-id 0)

(defun omnigent-automations--face (status)
  "Return the face for run STATUS."
  (pcase status
    ((or "starting" "running") 'omnigent-automation-running)
    ("failed" 'omnigent-automation-failed)
    ("succeeded" 'omnigent-automation-succeeded)
    ("skipped" 'omnigent-automation-inactive)
    ('nil 'shadow)
    (_ 'default)))

(defun omnigent-automations--time (seconds)
  "Format epoch SECONDS for the list."
  (if (numberp seconds)
      (format-time-string "%Y-%m-%d %H:%M" seconds)
    (propertize "-" 'face 'shadow)))

(defun omnigent-automations--entry (task)
  "Build the list entry for TASK."
  (let* ((state (alist-get 'state task))
         (inactive (member state '("paused" "completed")))
         (status (alist-get 'last_run_status task))
         (label (format "%s, last run: %s" state (or status "never")))
         (time (alist-get 'last_run_at task))
         (last
          (cond
           ((member
             status '("running" "starting" "scheduled" "queued"))
            (capitalize status))
           (time
            (concat
             (if (equal status "failed")
                 "! "
               "")
             (omnigent-automations--time time)))
           (status
            (capitalize status))
           (t
            "Never"))))
    (list
     (alist-get 'id task)
     (vector
      (propertize (concat
                   (alist-get 'name task)
                   (if inactive
                       (format " (%s)" state)
                     ""))
                  'face
                  (if inactive
                      'omnigent-automation-inactive
                    'default)
                  'help-echo label)
      (cond
       ((alist-get 'trigger_config task)
        "Session event")
       ((string-match-p
         "omnigent-trigger" (or (alist-get 'prompt task) ""))
        "Provider")
       (t
        (or (alist-get 'rrule task) "Trigger")))
      (omnigent-automations--time (alist-get 'next_run_at task))
      (propertize last
                  'face
                  (omnigent-automations--face status)
                  'help-echo
                  label)))))

(defun omnigent-automations--announce ()
  "Report state and result when selection changes."
  (let ((id (tabulated-list-get-id)))
    (unless (equal id omnigent-automations--selection)
      (setq omnigent-automations--selection id)
      (when-let* ((entry (tabulated-list-get-entry))
                  (help
                   (get-text-property 0 'help-echo (aref entry 0))))
        (message "%s" help)))))

(defun omnigent-automations--print ()
  "Redraw tasks and preserve the selected ID."
  (setq tabulated-list-entries
        (mapcar
         #'omnigent-automations--entry omnigent-automations--tasks))
  (tabulated-list-print t))

(defun omnigent-automations--check-server ()
  "Prevent operations on a different server."
  (unless (equal omnigent-automations--server omnigent-server-url)
    (user-error "Server changed. Reopen automations")))

(defun omnigent-automations--request
    (method path callback &optional data)
  "Request METHOD PATH with DATA and deliver STATUS and BODY to CALLBACK here."
  (omnigent-automations--check-server)
  (let ((buffer (current-buffer))
        (server omnigent-server-url))
    (omnigent-transport-request
     method path
     (lambda (status body)
       (when (and (buffer-live-p buffer)
                  (equal server omnigent-server-url))
         (with-current-buffer buffer
           (when (equal server omnigent-automations--server)
             (funcall callback status body)))))
     data)))

(defun omnigent-automations--refresh ()
  "Load capabilities and refresh the automation list."
  (let ((serial (cl-incf omnigent-automations--refresh-id)))
    (setq header-line-format "Loading automations…")
    (omnigent-automations--request
     "GET" "/v1/info"
     (lambda (status info)
       (when (= serial omnigent-automations--refresh-id)
         (cond
          ((not (omnigent-transport-success-p status))
           (setq header-line-format
                 (omnigent-transport-error-message
                  "Read server info" status info)))
          ((not
            (and (listp info)
                 (eq t (alist-get 'automations_enabled info))))
           (setq
            omnigent-automations--tasks nil
            header-line-format "Automations unavailable on this server")
           (omnigent-automations--print))
          (t
           (setq omnigent-automations--info info)
           (omnigent-automations--request
            "GET" omnigent-automations--path
            (lambda (code body)
              (when (= serial omnigent-automations--refresh-id)
                (if (and (omnigent-transport-success-p code)
                         (listp body)
                         (vectorp (alist-get 'scheduled_tasks body)))
                    (progn
                      (setq omnigent-automations--tasks
                            (append
                             (alist-get 'scheduled_tasks body) nil))
                      (omnigent-automations--print)
                      (if omnigent-automations--tasks
                          (tabulated-list-init-header)
                        (setq header-line-format "No automations")))
                  (setq header-line-format
                        (omnigent-transport-error-message
                         "List automations" code body)))))))))))))
(defun omnigent-automations--at-point ()
  "Return the selected automation, refusing actions on child rows."
  (or (seq-find
       (lambda (task)
         (equal (tabulated-list-get-id) (alist-get 'id task)))
       omnigent-automations--tasks)
      (user-error "Select an automation row")))

(provide 'omnigent-automations)
;;; omnigent-automations.el ends here
