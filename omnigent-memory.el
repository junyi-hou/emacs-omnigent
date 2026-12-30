;;; omnigent-memory.el --- Personal memory requests and buffers -*- lexical-binding: t; -*-

;;; Code:
(require 'omnigent-transport)
(require 'tabulated-list)
(require 'markdown-mode)

(defconst omnigent-memory--settings "/v1/settings/managed-memory")
(defvar-local omnigent-memory--server nil)
(defvar-local omnigent-memory--busy nil)
(defvar-local omnigent-memory--repository nil)
(defvar-local omnigent-memory--entries nil)
(defvar-local omnigent-memory--enabled nil)
(defvar-local omnigent-memory--search nil)
(defvar-local omnigent-memory--original nil)
(defvar-local omnigent-memory--description nil)
(defvar-local omnigent-memory--list nil)
(defvar-local omnigent-memory--path nil)
(defvar-local omnigent-memory--summary nil)

(defun omnigent-memory--request
    (method path callback &optional data missing)
  "Send METHOD to PATH with DATA and run CALLBACK here on success.
When MISSING is non-nil, deliver nil for a missing entry."
  (unless (and omnigent-memory--server
               (equal omnigent-memory--server omnigent-server-url))
    (user-error "Open memory on the current server"))
  (when omnigent-memory--busy
    (user-error "Memory request in progress"))
  (let ((buffer (current-buffer)))
    (setq omnigent-memory--busy t)
    (when (derived-mode-p 'omnigent-memory-detail-mode)
      (setq buffer-read-only t))
    (omnigent-transport-request
     method path
     (lambda (status body)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq omnigent-memory--busy nil)
           (when (derived-mode-p 'omnigent-memory-detail-mode)
             (setq buffer-read-only nil))
           (cond
            ((not (equal omnigent-memory--server omnigent-server-url))
             (message "Memory server changed"))
            ((omnigent-transport-success-p status)
             (funcall callback body))
            ((and missing (eq status 404))
             (funcall callback nil))
            (t
             (message "%s"
                      (omnigent-transport-error-message
                       "Memory" status body)))))))
     data)))

(defun omnigent-memory--prefixes ()
  "Return path prefixes for the current repository and saved notes."
  (let ((paths (list "/feedback/" "/user/")))
    (when omnigent-memory--repository
      (push
       (format "/projects/%s/" omnigent-memory--repository) paths))
    (dolist (entry omnigent-memory--entries)
      (let ((path (alist-get 'path entry)))
        (when (string-match "\\`/projects/[^/]+/" path)
          (push (match-string 0 path) paths))))
    (delete-dups (nreverse paths))))

(defun omnigent-memory--render (entries &optional search)
  "Show ENTRIES, optionally as SEARCH results."
  (setq tabulated-list-entries
        (mapcar
         (lambda (entry)
           (let ((path (alist-get 'path entry)))
             (list
              path
              (vector
               path (or (alist-get 'description entry) "")
               (format-time-string "%Y-%m-%d %H:%M"
                                   (alist-get 'updated_at entry))))))
         entries))
  (tabulated-list-print t)
  (message "%d %s"
           (length entries)
           (if search
               "memory matches"
             "saved memories")))

(defun omnigent-memory--page (&optional token previous)
  "Load the page at TOKEN after PREVIOUS entries."
  (omnigent-memory--request
   "GET"
   (concat
    "/v1/memory/entries"
    (when token
      (concat "?page_token=" (url-hexify-string token))))
   (lambda (body)
     (let ((entries
            (nconc previous (append (alist-get 'entries body) nil))))
       (if-let* ((next (alist-get 'next_page_token body)))
           (omnigent-memory--page next entries)
         (setq omnigent-memory--entries entries)
         (omnigent-memory--render entries))))))

(defun omnigent-memory--preference (body)
  "Record the managed memory preference from BODY."
  (setq
   omnigent-memory--enabled (alist-get 'enabled body)
   mode-line-process
   (if (eq t omnigent-memory--enabled)
       " Agent memory on  ? Menu"
     " Agent memory off  ? Menu"))
  (force-mode-line-update))

(defun omnigent-memory--entry-url (path)
  "Return the request URL for PATH."
  (concat "/v1/memory/entry?path=" (url-hexify-string path)))

(defun omnigent-memory--at-point ()
  "Return the selected entry path."
  (or (tabulated-list-get-id) (user-error "Select a memory")))

(declare-function omnigent-memory-detail-mode "omnigent")
(declare-function omnigent-memory-refresh "omnigent")

(defun omnigent-memory--check-path (path)
  "Signal a user error unless PATH names a memory topic."
  (when (or (not (string-prefix-p "/" path))
            (string-suffix-p "/" path))
    (user-error "Enter an absolute path ending in a topic"))
  path)

(defun omnigent-memory--describe ()
  "Show the path and description above the editable Markdown."
  (overlay-put
   omnigent-memory--summary 'before-string
   (propertize (concat
                (format "Path         %s\n"
                        (or omnigent-memory--path "Choose a path"))
                (format "Description  %s\n"
                        (or omnigent-memory--description ""))
                (let ((old
                       (alist-get 'path omnigent-memory--original)))
                  (when (and old
                             (not (equal old omnigent-memory--path)))
                    (format "Saving moves the note from %s\n" old)))
                "\n")
               'face 'shadow)))

(defun omnigent-memory--open (entry)
  "Open ENTRY in a memory details buffer.
ENTRY is the server copy, or nil for a new note."
  (let ((source (current-buffer))
        (repository omnigent-memory--repository)
        (entries omnigent-memory--entries)
        (path (alist-get 'path entry)))
    (pop-to-buffer
     (generate-new-buffer
      (if path
          (format "*Memory %s*" path)
        "*New memory*")))
    (omnigent-memory-detail-mode)
    (insert (or (alist-get 'content entry) ""))
    (goto-char (point-min))
    (setq
     omnigent-memory--original entry
     omnigent-memory--path path
     omnigent-memory--description (alist-get 'description entry)
     omnigent-memory--list source
     omnigent-memory--repository repository
     omnigent-memory--entries entries
     omnigent-memory--server omnigent-server-url
     omnigent-memory--summary (make-overlay (point-min) (point-max) nil nil t))
    (set-buffer-modified-p nil)
    (omnigent-memory--describe)))

(defun omnigent-memory--discard-p ()
  "Confirm before discarding local memory changes."
  (and (not omnigent-memory--busy)
       (or (not (buffer-modified-p))
           (yes-or-no-p "Discard memory changes? "))))

(defun omnigent-memory--finish ()
  "Close the saved draft and reload its list."
  (let ((source omnigent-memory--list))
    (set-buffer-modified-p nil)
    (kill-buffer)
    (when (buffer-live-p source)
      (with-current-buffer source
        (omnigent-memory-refresh)))))

(provide 'omnigent-memory)
;;; omnigent-memory.el ends here
