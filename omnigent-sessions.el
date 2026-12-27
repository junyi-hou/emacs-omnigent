;;; omnigent-sessions.el --- Session list and server actions -*- lexical-binding: t; -*-

;;; Commentary:
;; Maintain and display the session list.  Manage server actions.

;;; Code:

(require 'cl-lib)
(require 'button)
(require 'seq)
(require 'omnigent-transport)
(require 'omnigent-workspace)

(defvar vertico--input)
(declare-function vertico--exhibit "vertico")

(defvar omnigent-sessions nil
  "List of root session alists from the server.")
(defvar omnigent-sessions-projects nil
  "List of project alists from the current server.")
(defvar omnigent-sessions--project-lists
  (make-hash-table :test 'equal)
  "Map project keys to limit, fetched rows, whether more exist, and live patches.")
(defvar omnigent-sessions--project-more (make-hash-table :test 'equal)
  "Map project keys to pagination check states.")

(defvar omnigent-sessions--missing-projects
  (make-hash-table :test 'equal))
(defvar omnigent-sessions--project-generation 0
  "Generation of the current project data.")

(defun omnigent-sessions-project-key (session)
  "Return SESSION's project ID or the symbol unassigned."
  (let ((id (alist-get 'project_id session)))
    (if (and id
             (not (gethash id omnigent-sessions--missing-projects)))
        id
      'unassigned)))

(defun omnigent-sessions--archive-visible-p (row)
  "Return non-nil if ROW belongs in the active session tree."
  (not (eq (alist-get 'archived row) t)))

(defun omnigent-sessions-search-archived (query current receive)
  "Pass each page of archived QUERY matches to RECEIVE while CURRENT returns true."
  (let (cursors)
    (cl-labels
     ((fetch
       ()
       (omnigent-transport-search-archived
        query (car cursors)
        (lambda (status body)
          (when (funcall current)
            (cond
             ((not (omnigent-transport-success-p status))
              (message "%s"
                       (omnigent-transport-error-message
                        "Search archive" status body)))
             ((not (omnigent-sessions--rows-p body 'data 'id))
              (message "Invalid archive search response"))
             (t
              (funcall receive
                       (seq-filter
                        (lambda (row)
                          (eq t (alist-get 'archived row)))
                        (alist-get 'data body)))
              (when (eq t (alist-get 'has_more body))
                (let ((cursor (alist-get 'last_id body)))
                  (if (and (stringp cursor)
                           (not (string-empty-p cursor))
                           (not (member cursor cursors)))
                      (progn
                        (push cursor cursors)
                        (fetch))
                    (message
                     "Invalid archive search cursor")))))))))))
     (fetch))))

(defun omnigent-sessions-visible ()
  "Return global session rows with project fetches applied."
  (if (= 0 (hash-table-count omnigent-sessions--project-lists))
      (seq-filter
       #'omnigent-sessions--archive-visible-p omnigent-sessions)
    (let (rows)
      (maphash
       (lambda (_key entry)
         (when (cadr entry)
           (setq rows (append (cadr entry) rows))))
       omnigent-sessions--project-lists)
      (setq rows
            (append
             rows
             (cl-remove-if
              (lambda (row)
                (let ((entry
                       (gethash
                        (omnigent-sessions-project-key row)
                        omnigent-sessions--project-lists)))
                  (and entry (or (zerop (car entry)) (cadr entry)))))
              omnigent-sessions)))
      (cl-delete-duplicates
       (seq-filter #'omnigent-sessions--archive-visible-p rows)
       :key (lambda (row) (alist-get 'id row))
       :test #'equal
       :from-end t))))

(defun omnigent-sessions-fetch-project (key limit)
  "Fetch up to LIMIT sessions for project KEY and replace its displayed rows."
  (let* ((name
          (if (eq key 'unassigned)
              ""
            (alist-get
             'name
             (cl-find
              key
              omnigent-sessions-projects
              :key (lambda (row) (alist-get 'id row))
              :test #'equal))))
         (old (gethash key omnigent-sessions--project-lists))
         (entry
          (list
           limit
           (and (> limit 0) (cadr old))
           (and (> limit 0) (nth 2 old))
           (and (> limit 0) (make-hash-table :test 'equal))))
         (generation omnigent-sessions--project-generation))
    (when name
      (puthash key entry omnigent-sessions--project-lists)
      (if (zerop limit)
          (progn
            (omnigent-sessions--watch)
            (run-hooks 'omnigent-sessions-change-hook))
        (omnigent-transport-list-sessions
         (lambda (status body)
           (when (and (= generation
                         omnigent-sessions--project-generation)
                      (eq
                       entry
                       (gethash
                        key omnigent-sessions--project-lists)))
             (let ((patches (nth 3 entry)))
               (setf (nth 3 entry) nil)
               (cond
                ((not (omnigent-transport-success-p status))
                 (omnigent-sessions--error
                  "List project sessions" status
                  body))
                ((not (omnigent-sessions--rows-p body 'data 'id))
                 (omnigent-sessions--error
                  "List project sessions" nil
                  "Invalid session list response"))
                (t
                 (setf
                  (cadr entry)
                  (or
                   (cl-remove-if-not
                    (lambda (row)
                      (and row
                           (not (alist-get 'parent_session_id row))
                           (omnigent-sessions--archive-visible-p row)
                           (equal
                            key (omnigent-sessions-project-key row))))
                    (mapcar
                     (lambda (row)
                       (gethash (alist-get 'id row) patches row))
                     (alist-get 'data body)))
                   ;; Distinguish an empty result from a pending request.
                   [])
                  (nth 2 entry) (eq (alist-get 'has_more body) t))
                 (omnigent-sessions--watch)
                 (run-hooks 'omnigent-sessions-change-hook))))))
         name limit)))))

(defvar omnigent-sessions--project-catalog nil)
(defvar omnigent-sessions--project-request nil
  "Active catalog request token followed by waiting picker callbacks.")

(defvar omnigent-sessions-truncated nil
  "Non-nil when the server reports more sessions than were fetched.")
(defvar omnigent-sessions-updates nil
  "Primary transport handle for session updates, or nil when not started.")
(defvar omnigent-sessions--extra-updates nil
  "Additional session update handles for watch sets over 500 IDs.")
(defvar omnigent-sessions-change-hook nil
  "Hook run without arguments after session list changes.")
(defvar omnigent-sessions-frame-hook nil
  "Hook called with each parsed session update frame.")
(defvar omnigent-sessions-error-hook '(message)
  "Hook called with an error description string.")
(defvar omnigent-sessions-open-hook nil
  "Hook called with a newly created session alist so a frontend can open it.")
(defvar omnigent-sessions-connect-hook nil
  "Hook called each time the session-updates WebSocket opens.")
(defvar omnigent-sessions--refresh-number 0)
(defvar omnigent-sessions--refresh-state nil
  "Active root request number paired with a pending refresh flag.")
(defvar omnigent-sessions--buffers nil)
(defvar omnigent-sessions--refresh-live-rows nil
  "WebSocket rows seen during the current root refresh, with nil for removals.")

(defvar omnigent-sessions--children (make-hash-table :test 'equal)
  "Map parent IDs to cached child rows.")
(defvar omnigent-sessions--child-requests
  (make-hash-table :test 'equal)
  "Map parent IDs to a follow-up function, owner buffer, and row patches.")
(defvar omnigent-sessions--watched-ids nil
  "IDs submitted across all session-updates watches.")
(defvar omnigent-sessions--writes nil
  "Pending session writes.  Each holds an ID, live row and overlap flag.")

(defconst omnigent-sessions--watch-limit 500
  "Maximum number of session IDs in one WebSocket watch.")

(defun omnigent-sessions-children (id)
  "Return known children of session ID."
  (gethash id omnigent-sessions--children))

(defvar omnigent-sessions--side-chats (make-hash-table :test 'equal)
  "Map source session IDs to saved side chat rows.")

(defvar omnigent-sessions--side-chat-requests
  (make-hash-table :test 'equal)
  "Map source session IDs to active side chat list requests.")

(defun omnigent-sessions--refresh-side-chats (id)
  "Load all saved side chats for ID and refresh the session list."
  (unless (gethash id omnigent-sessions--side-chat-requests)
    (let ((request (make-symbol "side-chats"))
          (path (omnigent-transport--session-path id "/side_chats"))
          rows)
      (puthash id request omnigent-sessions--side-chat-requests)
      (cl-labels
       ((page
         (cursors)
         (omnigent-transport--request
          id "GET"
          (if cursors
              (concat
               path "?after=" (url-hexify-string (car cursors)))
            path)
          (lambda (status body)
            (when (eq
                   request
                   (gethash id omnigent-sessions--side-chat-requests))
              (let* ((valid
                      (and (omnigent-transport-success-p status)
                           (omnigent-sessions--rows-p body 'data
                                                      'id)))
                     (more
                      (and valid (eq (alist-get 'has_more body) t)))
                     (cursor (and more (alist-get 'last_id body))))
                (when valid
                  (dolist (row (append (alist-get 'data body) nil))
                    (push (cons '(omnigent-side-chat . t) row) rows)))
                (if (and (stringp cursor)
                         (not (string-empty-p cursor))
                         (not (member cursor cursors)))
                    (page (cons cursor cursors))
                  (remhash id omnigent-sessions--side-chat-requests)
                  (cond
                   ((and valid (not more))
                    (puthash
                     id (nreverse rows) omnigent-sessions--side-chats)
                    (omnigent-session-render))
                   ((eql status 404)
                    ;; Older servers do not expose side chat listings.
                    (remhash id omnigent-sessions--side-chats)
                    (omnigent-session-render))
                   ((not valid)
                    (omnigent-sessions--error "List side chats" status
                                              body))
                   (t
                    (omnigent-sessions--error
                     "List side chats" nil
                     "Invalid page cursor"))))))))))
       (page nil)))))

(defun omnigent-sessions-row (id)
  "Return the root, child, or side chat session row for ID."
  (or (cl-find
       id
       (omnigent-sessions-visible)
       :key (lambda (row) (alist-get 'id row))
       :test #'equal)
      (catch 'row
        (dolist (table
                 (list
                  omnigent-sessions--children
                  omnigent-sessions--side-chats))
          (maphash
           (lambda (_ rows)
             (when-let* ((row
                          (cl-find
                           id rows
                           :key
                           (lambda (row) (alist-get 'id row))
                           :test #'equal)))
               (throw 'row row)))
           table)))))

(defun omnigent-sessions--merge-child (row fields)
  "Return ROW with the supplied FIELDS updated."
  (append
   fields
   (cl-remove-if (lambda (field) (assq (car field) fields)) row)))

(defun omnigent-sessions--child-change (parent id fields)
  "Update child ID of PARENT with FIELDS, or remove it if FIELDS is nil."
  (when-let* ((request
               (gethash parent omnigent-sessions--child-requests)))
    (let ((old (assoc id (cddr request))))
      (setcdr
       (cdr request)
       (cons
        (cons
         id
         (and fields
              (omnigent-sessions--merge-child (cdr old) fields)))
        (delq old (cddr request))))))
  (when-let* ((rows (omnigent-sessions-children parent)))
    (puthash
     parent
     (delq
      nil
      (mapcar
       (lambda (row)
         (if (equal id (alist-get 'id row))
             (and fields (omnigent-sessions--merge-child row fields))
           row))
       rows))
     omnigent-sessions--children)))

(defun omnigent-sessions--remove-child (id)
  "Remove ID from cached children and record it in active child requests."
  (remhash id omnigent-sessions--child-requests)
  (remhash id omnigent-sessions--children)
  (maphash
   (lambda (parent _request)
     (omnigent-sessions--child-change parent id nil))
   omnigent-sessions--child-requests)
  (maphash
   (lambda (parent _rows)
     (unless (gethash parent omnigent-sessions--child-requests)
       (omnigent-sessions--child-change parent id nil)))
   omnigent-sessions--children))

(defun omnigent-sessions--child-page
    (id buffer request rows cursors on-success)
  "Fetch child rows for ID on behalf of BUFFER.
Track ROWS and CURSORS for REQUEST. Call ON-SUCCESS with the refreshed rows."
  (condition-case err
      (omnigent-transport-list-child-sessions
       id
       (lambda (status body)
         (when (and (eq
                     request
                     (gethash id omnigent-sessions--child-requests))
                    (or (null buffer) (buffer-live-p buffer)))
           (let* ((valid
                   (and (omnigent-transport-success-p status)
                        (omnigent-sessions--rows-p body 'data 'id)))
                  (more (and valid (eq (alist-get 'has_more body) t)))
                  (cursor (and more (alist-get 'last_id body))))
             (when valid
               (setq rows
                     (nconc
                      rows (append (alist-get 'data body) nil))))
             (if (and more
                      (stringp cursor)
                      (not (string-empty-p cursor))
                      (not (member cursor cursors)))
                 (omnigent-sessions--child-page
                  id
                  buffer
                  request
                  rows
                  (cons cursor cursors)
                  on-success)
               (remhash id omnigent-sessions--child-requests)
               (cond
                ((not (omnigent-transport-success-p status))
                 (omnigent-sessions--error
                  "List child sessions" status
                  body))
                ((or (not valid) more)
                 (omnigent-sessions--error
                  "List child sessions" nil
                  "Invalid child session list"))
                (t
                 (puthash
                  id
                  (delq
                   nil
                   (mapcar
                    (lambda (row)
                      (if-let* ((patch
                                 (assoc
                                  (alist-get 'id row)
                                  (cddr request))))
                          (and (cdr patch)
                               (omnigent-sessions--merge-child
                                row (cdr patch)))
                        row))
                    rows))
                  omnigent-sessions--children)
                 (omnigent-sessions--watch)
                 (if on-success
                     (progn
                       (omnigent-session-render)
                       (funcall on-success
                                (omnigent-sessions-children id)))
                   (run-hooks 'omnigent-sessions-change-hook))))
               (when (car request)
                 (funcall (car request)))))))
       (car cursors))
    (error
     (when (eq request (gethash id omnigent-sessions--child-requests))
       (remhash id omnigent-sessions--child-requests)
       (omnigent-sessions--error "List child sessions" nil
                                 (error-message-string err))))))

(defun omnigent-sessions--refresh-children
    (id buffer &optional on-success)
  "Refresh children of ID for BUFFER and call ON-SUCCESS with the rows.
Nil BUFFER requests reconciliation of a retained child list."
  (when (or (null buffer) (buffer-live-p buffer))
    (let ((request (gethash id omnigent-sessions--child-requests)))
      (if (and request
               (or (eq buffer (nth 1 request))
                   (buffer-live-p (nth 1 request))))
          (when (or on-success (not (car request)))
            (setcar
             request
             (lambda ()
               (omnigent-sessions--refresh-children
                id buffer
                on-success))))
        (let ((request (list nil buffer)))
          (puthash id request omnigent-sessions--child-requests)
          (omnigent-sessions--child-page
           id buffer request nil nil on-success))))))

(defun omnigent-sessions-refresh-children (id)
  "Refresh ID's child list while its conversation buffer is open."
  (when-let* ((buffer (omnigent-sessions-buffer id)))
    (omnigent-sessions--refresh-children id buffer)))

(defun omnigent-sessions--check-project-more (key name)
  "Check whether project KEY, queried as NAME, has more sessions."
  (when (and omnigent-sessions-truncated
             (not (gethash key omnigent-sessions--project-lists))
             (not (gethash key omnigent-sessions--project-more)))
    (let ((limit
           (cl-count
            key
            omnigent-sessions
            :key #'omnigent-sessions-project-key
            :test #'equal))
          (number omnigent-sessions--refresh-number)
          (checks omnigent-sessions--project-more))
      (when (> limit 0)
        (puthash key 'pending omnigent-sessions--project-more)
        (omnigent-transport-list-sessions
         (lambda (status body)
           (when (and (= number omnigent-sessions--refresh-number)
                      (eq checks omnigent-sessions--project-more))
             (if (and (omnigent-transport-success-p status)
                      (eq (alist-get 'has_more body) t))
                 (progn
                   (puthash key t omnigent-sessions--project-more)
                   (unless (gethash
                            key omnigent-sessions--project-lists)
                     (run-hooks 'omnigent-sessions-change-hook)))
               (puthash
                key 'complete omnigent-sessions--project-more))))
         name limit)))))

(defun omnigent-sessions--error (action status &optional body)
  "Report ACTION's failure STATUS and any server detail in BODY to the error hook."
  (run-hook-with-args 'omnigent-sessions-error-hook
                      (omnigent-transport-error-message
                       action status body)))

(defun omnigent-sessions--rows-p (body key &rest fields)
  "Return non-nil if BODY has an array at KEY with string FIELDS in each row."
  (and (listp body)
       (vectorp (alist-get key body))
       (cl-every
        (lambda (row)
          (and (listp row)
               (cl-every
                (lambda (field)
                  (stringp (alist-get field row)))
                fields)))
        (alist-get key body))))


(defun omnigent-sessions--refreshed (number status body)
  "Apply list BODY for refresh NUMBER when STATUS succeeds."
  (when (= number omnigent-sessions--refresh-number)
    (let ((live-rows omnigent-sessions--refresh-live-rows))
      (setq omnigent-sessions--refresh-live-rows nil)
      (cond
       ((not (omnigent-transport-success-p status))
        (omnigent-sessions--error "List sessions" status body))
       ((not (omnigent-sessions--rows-p body 'data 'id))
        (omnigent-sessions--error "List sessions" nil
                                  "Invalid session list response"))
       (t
        (let ((rows (append (alist-get 'data body) nil)))
          (when live-rows
            (setq rows
                  (delq
                   nil
                   (mapcar
                    (lambda (row)
                      (gethash (alist-get 'id row) live-rows row))
                    rows))))
          (dolist (entry omnigent-sessions--buffers)
            (when (and (buffer-live-p (cdr entry))
                       (not
                        (cl-find
                         (car entry)
                         rows
                         :key
                         (lambda (row) (alist-get 'id row))
                         :test #'equal)))
              (when-let* ((old
                           (cl-find
                            (car entry)
                            omnigent-sessions
                            :key
                            (lambda (row) (alist-get 'id row))
                            :test #'equal)))
                (push old rows))))
          (setq omnigent-sessions
                (cl-remove-if
                 (lambda (row)
                   (alist-get 'parent_session_id row))
                 rows)))
        (setq omnigent-sessions-truncated
              (eq (alist-get 'has_more body) t))
        (setq omnigent-sessions--project-more
              (make-hash-table :test 'equal))
        (omnigent-sessions--watch)
        (omnigent-sessions-refresh-projects)
        (run-hooks 'omnigent-sessions-change-hook)
        (omnigent-sessions--check-project-more 'unassigned ""))))))

(defun omnigent-sessions--project-frame (id item)
  "Apply live row ITEM for ID to loaded projects.  Nil ITEM removes ID."
  (let (known)
    (maphash
     (lambda (key entry)
       (when-let* ((patches (nth 3 entry)))
         (puthash id item patches))
       (when (seq-find
              (lambda (row) (equal (alist-get 'id row) id))
              (cadr entry))
         (setq known t)
         (setf (cadr entry)
               (or (delq
                    nil
                    (mapcar
                     (lambda (row)
                       (if (equal (alist-get 'id row) id)
                           (and item
                                (equal
                                 key
                                 (omnigent-sessions-project-key item))
                                item)
                         row))
                     (cadr entry)))
                   []))))
     omnigent-sessions--project-lists)
    known))

(defun omnigent-sessions--frame (frame)
  "Apply session update FRAME and notify the session hooks."
  (let ((type (alist-get 'type frame))
        unknown
        child-parents)
    (cond
     ((member type '("snapshot" "changed"))
      (dolist (item (append (alist-get 'items frame) nil))
        (let* ((id (alist-get 'id item))
               (parent (alist-get 'parent_session_id item))
               (old
                (seq-find
                 (lambda (row)
                   (equal id (alist-get 'id row)))
                 omnigent-sessions)))
          (unless (alist-get
                   'omnigent.side_chat (alist-get 'labels item))
            (omnigent-sessions--observe-write id item)
            (when omnigent-sessions--refresh-live-rows
              (puthash id item omnigent-sessions--refresh-live-rows))
            (let ((project-known
                   (omnigent-sessions--project-frame id item)))
              (cond
               (parent
                (when (and (equal type "changed")
                           (omnigent-sessions-buffer parent)
                           (not
                            (seq-find
                             (lambda (row)
                               (equal id (alist-get 'id row)))
                             (omnigent-sessions-children parent))))
                  (cl-pushnew parent child-parents :test #'equal))
                (omnigent-sessions--child-change parent id item))
               (old
                (setq omnigent-sessions
                      (mapcar
                       (lambda (row)
                         (if (eq row old)
                             item
                           row))
                       omnigent-sessions)))
               (t
                (when (and (not project-known)
                           (omnigent-sessions-buffer id))
                  (push item omnigent-sessions))
                (when (and (not project-known) (equal type "changed"))
                  (setq unknown t)))))))))
     ((equal type "removed")
      (let ((ids (append (alist-get 'ids frame) nil)))
        (dolist (id ids)
          (omnigent-sessions--observe-write id 'removed)
          (when omnigent-sessions--refresh-live-rows
            (puthash id nil omnigent-sessions--refresh-live-rows))
          (omnigent-sessions--project-frame id nil)
          (omnigent-sessions--remove-child id))
        (setq omnigent-sessions
              (cl-remove-if
               (lambda (row)
                 (member (alist-get 'id row) ids))
               omnigent-sessions))))
     ((equal type "projects_changed")
      (omnigent-sessions-invalidate-projects))
     ((equal type "access_changed")
      (setq unknown t)))
    (run-hook-with-args 'omnigent-sessions-frame-hook frame)
    (unless (equal type "heartbeat")
      (omnigent-sessions--watch)
      (run-hooks 'omnigent-sessions-change-hook))
    (dolist (parent child-parents)
      (omnigent-sessions-refresh-children parent))
    (when unknown
      (omnigent-session-refresh))))

(defun omnigent-sessions--watch ()
  "Reconcile WebSocket watches with the sessions known to this connection."
  (setq omnigent-sessions--buffers
        (cl-remove-if-not
         (lambda (entry) (buffer-live-p (cdr entry)))
         omnigent-sessions--buffers))
  (when omnigent-sessions-updates
    (let ((ids (mapcar #'car omnigent-sessions--buffers)))
      (dolist (row omnigent-sessions)
        (push (alist-get 'id row) ids))
      (maphash
       (lambda (_ entry)
         (dolist (row (append (cadr entry) nil))
           (push (alist-get 'id row) ids)))
       omnigent-sessions--project-lists)
      (maphash
       (lambda (_ rows)
         (dolist (row rows)
           (push (alist-get 'id row) ids)))
       omnigent-sessions--children)
      (setq ids (sort (delete-dups ids) #'string<))
      (unless (equal ids omnigent-sessions--watched-ids)
        (let ((old
               (seq-partition
                omnigent-sessions--watched-ids
                omnigent-sessions--watch-limit))
              (handles
               (cons
                omnigent-sessions-updates
                omnigent-sessions--extra-updates))
              (chunks
               (or (seq-partition ids omnigent-sessions--watch-limit)
                   '(nil)))
              extras)
          (dolist (chunk chunks)
            (let ((handle
                   (or (pop handles)
                       (omnigent-sessions--start-updates))))
              (unless (equal chunk (pop old))
                (omnigent-transport-set-session-updates-watch
                 handle chunk))
              (unless (eq handle omnigent-sessions-updates)
                (push handle extras))))
          (mapc #'omnigent-transport-stop-session-updates handles)
          (setq
           omnigent-sessions--extra-updates (nreverse extras)
           omnigent-sessions--watched-ids ids))))))

(defun omnigent-sessions-buffer (id)
  "Return the live conversation buffer for ID, or nil."
  (let ((buffer (cdr (assoc id omnigent-sessions--buffers))))
    (and (buffer-live-p buffer) buffer)))

(defun omnigent-sessions-register-buffer (id buffer)
  "Register conversation BUFFER for session ID.
Signal a user error if ID already has a different live buffer or the
500-session watch limit is reached.  Remove the registration when BUFFER dies."
  (let ((existing (assoc id omnigent-sessions--buffers)))
    (when (and existing (not (buffer-live-p (cdr existing))))
      (setq
       omnigent-sessions--buffers (delq existing omnigent-sessions--buffers)
       existing nil))
    (when (and existing (not (eq buffer (cdr existing))))
      (user-error "Session already has a conversation buffer"))
    (unless existing
      (omnigent-sessions--watch)
      (when (>= (length omnigent-sessions--buffers) 500)
        (user-error
         "Cannot open another session: the watch limit is 500"))
      (push (cons id buffer) omnigent-sessions--buffers)
      (with-current-buffer buffer
        (add-hook 'kill-buffer-hook #'omnigent-sessions--buffer-killed
                  nil
                  t))
      (omnigent-sessions--watch))))

(defun omnigent-sessions--buffer-killed ()
  "Remove the current buffer's registration and update the watch set."
  (when-let* ((entry
               (rassq (current-buffer) omnigent-sessions--buffers)))
    (remhash (car entry) omnigent-sessions--child-requests)
    (setq omnigent-sessions--buffers
          (delq entry omnigent-sessions--buffers))
    (omnigent-sessions--watch)
    (run-hooks 'omnigent-sessions-change-hook)))

(defun omnigent-sessions--close-conversation (id)
  "Close the registered conversation buffer for session ID."
  (when-let* ((buffer (omnigent-sessions-buffer id)))
    (if-let* ((window (get-buffer-window buffer t)))
        (with-selected-window window
          (kill-buffer-and-window))
      (kill-buffer buffer))))

(defun omnigent-sessions-show-project (project)
  "Add PROJECT to the displayed project list and notify the frontend."
  (let ((id (alist-get 'id project)))
    (unless (cl-find
             id
             omnigent-sessions-projects
             :key (lambda (row) (alist-get 'id row))
             :test #'equal)
      (setq omnigent-sessions-projects
            (append omnigent-sessions-projects (list project)))
      (run-hooks 'omnigent-sessions-change-hook))))

(defun omnigent-sessions-create-project (name &optional repository)
  "Create and show a server project named NAME with optional REPOSITORY URL."
  (omnigent-transport-request
   "POST" "/v1/projects"
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "Create project" status body))
      ((not
        (and (listp body)
             (stringp (alist-get 'id body))
             (stringp (alist-get 'name body))))
       (omnigent-sessions--error "Create project" nil
                                 "Invalid project response"))
      (t
       (remhash
        (alist-get 'id body) omnigent-sessions--missing-projects)
       (omnigent-sessions-show-project body)
       (omnigent-sessions-invalidate-projects)
       (omnigent-sessions-fetch-project
        (alist-get 'id body)
        (max 1 (min 1000 omnigent-transport-session-limit)))
       (run-hooks 'omnigent-sessions-change-hook))))
   `(("name" . ,name)
     ,@
     (when repository
       `(("config" . (("repository" . (("url" . ,repository))))))))))

(defun omnigent-sessions-delete-project (id)
  "Archive and unassign all sessions in project ID before deleting the project."
  (let ((generation omnigent-sessions--project-generation))
    (omnigent-transport-request
     "GET" (concat "/v1/projects/" (url-hexify-string id))
     (lambda (status body)
       (cond
        ((/= generation omnigent-sessions--project-generation)
         (unless (gethash id omnigent-sessions--missing-projects)
           (omnigent-sessions-delete-project id)))
        ((not (omnigent-transport-success-p status))
         (omnigent-sessions--error "Read project" status body))
        ((not (and (listp body) (stringp (alist-get 'name body))))
         (omnigent-sessions--error "Read project" nil
                                   "Invalid project response"))
        (t
         (omnigent-sessions--project-members
          id (alist-get 'name body) nil nil)))))))

(defun omnigent-sessions--project-members (id name after members)
  "Collect members of project ID named NAME after cursor AFTER into MEMBERS."
  (omnigent-transport-request
   "GET"
   (concat
    "/v1/sessions?limit=1000&include_archived=true&sort_by=created_at&order=asc&project="
    (url-hexify-string name)
    (when after
      (concat "&after=" (url-hexify-string after))))
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "List project members" status body))
      ((not
        (and (omnigent-sessions--rows-p body 'data 'id)
             (memq (alist-get 'has_more body) '(t :json-false))))
       (omnigent-sessions--error "List project members" nil
                                 "Invalid session list response"))
      (t
       (dolist (row (append (alist-get 'data body) nil))
         (when (equal id (alist-get 'project_id row))
           (push (alist-get 'id row) members)))
       (if (eq (alist-get 'has_more body) t)
           (let ((next (alist-get 'last_id body)))
             (if (and (stringp next)
                      (not (string-empty-p next))
                      (not (equal next after)))
                 (omnigent-sessions--project-members
                  id name next members)
               (omnigent-sessions--error
                "List project members" nil
                "Invalid session list cursor")))
         (omnigent-sessions--archive-project-members
          id (delete-dups members))))))))

(defun omnigent-sessions--archive-project-members (id members)
  "Archive and unassign MEMBERS in sequence, then delete project ID."
  (if-let* ((session (car members)))
      (omnigent-transport--request
       session "PATCH" (omnigent-transport--session-path session)
       (lambda (status body)
         (if (omnigent-transport-success-p status)
             (progn
               (omnigent-sessions--close-conversation session)
               (omnigent-sessions--archive-project-members
                id (cdr members)))
           (omnigent-sessions--error
            (format "Archive and unassign session %s (project kept)"
                    session)
            status
            body)
           (omnigent-session-refresh)))
       '(("archived" . t) ("project_id" . "")))
    (omnigent-sessions--delete-empty-project id)))

(defun omnigent-sessions--delete-empty-project (id)
  "Delete server project ID and refresh the session list."
  (omnigent-transport-request
   "DELETE" (concat "/v1/projects/" (url-hexify-string id))
   (lambda (status body)
     (if (omnigent-transport-success-p status)
         (progn
           (setq omnigent-sessions-projects
                 (cl-remove
                  id
                  omnigent-sessions-projects
                  :key (lambda (row) (alist-get 'id row))
                  :test #'equal))
           (puthash id t omnigent-sessions--missing-projects)
           (remhash id omnigent-sessions--project-lists)
           (omnigent-sessions-invalidate-projects)
           (run-hooks 'omnigent-sessions-change-hook)
           (omnigent-session-refresh))
       (omnigent-sessions--error "Delete project" status body)
       (omnigent-session-refresh)))))

(defun omnigent-sessions--apply-project-catalog (catalog)
  "Refresh displayed projects and loaded project lists from CATALOG."
  (let ((by-id (make-hash-table :test 'equal))
        (displayed
         (mapcar
          (lambda (row) (alist-get 'id row))
          omnigent-sessions-projects))
        (referenced
         (mapcar
          (lambda (row) (alist-get 'project_id row))
          omnigent-sessions)))
    (seq-doseq (project catalog)
      (let ((id (alist-get 'id project)))
        (puthash id project by-id)
        (remhash id omnigent-sessions--missing-projects)))
    (dolist (id displayed)
      (unless (gethash id by-id)
        (puthash id t omnigent-sessions--missing-projects)
        (remhash id omnigent-sessions--project-lists)))
    (setq omnigent-sessions-projects
          (delq
           nil
           (mapcar
            (lambda (id) (gethash id by-id))
            (delete-dups (append displayed referenced))))))
  (maphash
   (lambda (key entry)
     (when (> (car entry) 0)
       (omnigent-sessions-fetch-project key (car entry))))
   omnigent-sessions--project-lists)
  (omnigent-sessions--check-project-more 'unassigned "")
  (dolist (project omnigent-sessions-projects)
    (omnigent-sessions--check-project-more
     (alist-get 'id project) (alist-get 'name project)))
  (omnigent-sessions--watch)
  (run-hooks 'omnigent-sessions-change-hook))

(defun omnigent-sessions--project-catalog-response
    (request status body)
  "Apply BODY for the current catalog REQUEST when STATUS succeeds."
  (when (eq request omnigent-sessions--project-request)
    (setq omnigent-sessions--project-request nil)
    (cond
     ((not (omnigent-transport-success-p status))
      (omnigent-sessions--error "List projects" status body))
     ((not (omnigent-sessions--rows-p body 'data 'id 'name))
      (omnigent-sessions--error "List projects" nil
                                "Invalid project list"))
     (t
      (let ((catalog (alist-get 'data body)))
        (setq omnigent-sessions--project-catalog catalog)
        (omnigent-sessions--apply-project-catalog catalog)
        (dolist (callback (cdr request))
          (when (= (car request)
                   omnigent-sessions--project-generation)
            (funcall callback (append catalog nil)))))))))

(defun omnigent-sessions--request-project-catalog
    (&optional callbacks)
  "Fetch the catalog and call CALLBACKS once it is current."
  (if omnigent-sessions--project-request
      (setcdr
       omnigent-sessions--project-request
       (append (cdr omnigent-sessions--project-request) callbacks))
    (let ((request
           (cons omnigent-sessions--project-generation callbacks))
          sent)
      (setq omnigent-sessions--project-request request)
      (unwind-protect
          (progn
            (omnigent-transport-request
             "GET" "/v1/projects"
             (lambda (status body)
               (omnigent-sessions--project-catalog-response
                request status body)))
            (setq sent t))
        (when (and (not sent)
                   (eq request omnigent-sessions--project-request))
          (setq omnigent-sessions--project-request nil))))))

(defun omnigent-sessions-invalidate-projects ()
  "Discard obsolete project requests and fetch a current catalog."
  (let ((callbacks (cdr omnigent-sessions--project-request)))
    (cl-incf omnigent-sessions--project-generation)
    (setq
     omnigent-sessions--project-catalog nil
     omnigent-sessions--project-request nil
     omnigent-sessions--project-more (make-hash-table :test 'equal))
    (maphash
     (lambda (_key entry)
       (when (nth 3 entry)
         (setf (nth 3 entry) nil)))
     omnigent-sessions--project-lists)
    (omnigent-sessions--request-project-catalog callbacks)))

(defun omnigent-sessions-refresh-projects (&optional sessions)
  "Refresh the catalog, or fetch it if SESSIONS reference an unknown project."
  (when (or (null sessions)
            (seq-some
             (lambda (row)
               (let ((id (omnigent-sessions-project-key row)))
                 (and (stringp id)
                      (not
                       (seq-find
                        (lambda (project)
                          (equal id (alist-get 'id project)))
                        omnigent-sessions-projects)))))
             sessions))
    (omnigent-sessions--request-project-catalog)))

(defun omnigent-sessions-read-projects (callback)
  "Pass the cached or newly fetched project catalog to CALLBACK."
  (if omnigent-sessions--project-catalog
      (funcall callback
               (append omnigent-sessions--project-catalog nil))
    (omnigent-sessions--request-project-catalog (list callback))))

(defun omnigent-sessions--confirmed-row (id fields &optional insert)
  "Apply confirmed FIELDS to ID. With INSERT, add a missing root row.
Remove ID when FIELDS is nil. Return the affected root project keys."
  (let* ((old (omnigent-sessions--cached-row id))
         (row
          (and fields (omnigent-sessions--merge-child old fields)))
         (parent (alist-get 'parent_session_id (or row old)))
         (source
          (and old (not parent) (omnigent-sessions-project-key old)))
         (target
          (and row (not parent) (omnigent-sessions-project-key row)))
         (visible
          (and row (omnigent-sessions--archive-visible-p row)))
         (projects (delete-dups (delq nil (list source target)))))
    ;; A root response started before this write may still contain the old row.
    (cl-incf omnigent-sessions--refresh-number)
    (if parent
        (omnigent-sessions--child-change parent id row)
      (let ((roots
             (cl-remove
              id
              omnigent-sessions
              :key (lambda (entry) (alist-get 'id entry))
              :test #'equal)))
        (setq omnigent-sessions
              (if (and row (or old insert))
                  (cons row roots)
                roots)))
      (dolist (project projects)
        (when-let* ((entry
                     (gethash
                      project omnigent-sessions--project-lists))
                    (rows (cadr entry)))
          (let ((remaining
                 (cl-remove
                  id
                  (append rows nil)
                  :key
                  (lambda (entry) (alist-get 'id entry))
                  :test #'equal)))
            (setf (cadr entry)
                  (or (if (and visible (equal project target))
                          (cons row remaining)
                        remaining)
                      []))))))
    (maphash
     (lambda (_project entry)
       (when-let* ((patches (nth 3 entry)))
         (puthash id row patches)))
     omnigent-sessions--project-lists)
    (unless fields
      (omnigent-sessions--observe-write id 'removed)
      (omnigent-sessions--remove-child id))
    (omnigent-sessions--watch)
    (omnigent-session-render)
    projects))

(defun omnigent-sessions--refresh-affected-projects (projects)
  "Refetch loaded pages for the affected PROJECTS."
  (dolist (project projects)
    (when (stringp project)
      (omnigent-sessions-refresh-projects
       (list `((project_id . ,project)))))
    (when-let* ((entry
                 (gethash project omnigent-sessions--project-lists))
                ((> (car entry) 0)))
      (omnigent-sessions-fetch-project project (car entry)))))

(defun omnigent-sessions--observe-write (id item)
  "Record live ITEM or the symbol removed for pending writes to ID."
  (dolist (write omnigent-sessions--writes)
    (when (and (equal id (car write))
               (not (eq (nth 1 write) 'removed)))
      (setf (nth 1 write) item))))

(defun omnigent-sessions--list-fields (body)
  "Return session list fields from a session response BODY."
  (seq-remove
   (lambda (field)
     (memq (car field) '(items pending_inputs pending_elicitations)))
   body))

(defun omnigent-sessions--cached-row (id)
  "Return a cached row for ID, including a hidden root row."
  (or (omnigent-sessions-row id)
      (seq-find
       (lambda (row) (equal id (alist-get 'id row)))
       omnigent-sessions)))

(defun omnigent-sessions--finish-row-write (write fields body insert)
  "Apply confirmed FIELDS from BODY for WRITE and return affected projects.
With INSERT, use BODY to seed a missing row."
  (let* ((id (car write))
         (live (nth 1 write))
         (overlap (nth 2 write))
         (current (omnigent-sessions--cached-row id))
         (returned
          (and (listp body) (equal id (alist-get 'id body)) body))
         (seed
          (unless current
            (or live
                (and insert
                     returned
                     (omnigent-sessions--list-fields returned)))))
         (confirmed
          (mapcar
           (lambda (field)
             (or (assq (car field) returned) field))
           fields))
         (parent (alist-get 'parent_session_id (or current seed))))
    (dolist (other omnigent-sessions--writes)
      (when (equal id (car other))
        (setf (nth 2 other) t)
        (setq overlap t)))
    (prog1 (omnigent-sessions--confirmed-row
            id
            (omnigent-sessions--merge-child seed confirmed)
            seed)
      (when (or live overlap)
        (if parent
            (omnigent-sessions--refresh-children
             parent (omnigent-sessions-buffer parent))
          (omnigent-session-refresh))))))

(defun omnigent-sessions--row-write
    (id fields send done &optional insert)
  "Use SEND to write FIELDS for ID, then call DONE.
Pass the status, body, affected projects and whether the row is still current.
With INSERT, allow a complete response to supply a missing row."
  (let ((write (list id nil nil))
        sent)
    (push write omnigent-sessions--writes)
    (unwind-protect
        (progn
          (funcall send
                   (lambda (status body)
                     (let ((current
                            (and (memq
                                  write omnigent-sessions--writes)
                                 (not (eq (nth 1 write) 'removed))))
                           projects)
                       (setq omnigent-sessions--writes
                             (delq write omnigent-sessions--writes))
                       (unwind-protect
                           (when (and current
                                      (omnigent-transport-success-p
                                       status))
                             (setq
                              projects
                              (omnigent-sessions--finish-row-write
                               write fields body insert)))
                         (funcall done
                                  status
                                  body
                                  projects
                                  current)))))
          (setq sent t))
      (unless sent
        (setq omnigent-sessions--writes
              (delq write omnigent-sessions--writes))))))

(defun omnigent-sessions--toggle-project-mute (id)
  "Toggle mute for project ID, preserving its other configuration."
  (let ((path (concat "/v1/projects/" (url-hexify-string id)))
        (generation omnigent-sessions--project-generation))
    ;; The server replaces the entire configuration on PATCH.
    (omnigent-transport-request
     "GET" path
     (lambda (status body)
       (cond
        ((/= generation omnigent-sessions--project-generation)
         (omnigent-sessions--error "Toggle mute" nil
                                   "Project changed, try again"))
        ((not (omnigent-transport-success-p status))
         (omnigent-sessions--error "Read project" status body))
        ((not
          (and (listp body)
               (assq 'config body)
               (listp (alist-get 'config body))))
         (omnigent-sessions--error "Read project" nil
                                   "Invalid project configuration"))
        (t
         (let* ((config (copy-alist (alist-get 'config body)))
                (mute (not (eq (alist-get 'muted config) t))))
           (setf (alist-get 'muted config nil t) mute)
           (omnigent-transport-request
            "PATCH" path
            (lambda (code result)
              (if (omnigent-transport-success-p code)
                  (omnigent-sessions-invalidate-projects)
                (omnigent-sessions--error "Toggle project mute" code
                                          result)))
            `(("config" . ,(or config (make-hash-table))))))))))))

(defun omnigent-sessions--toggle-mute (id)
  "Toggle the current viewer's mute label for session ID."
  (if-let* ((row (omnigent-sessions--cached-row id)))
      (let* ((labels (copy-alist (alist-get 'labels row)))
             (mute (not (alist-get 'omnigent.muted labels))))
        (setf (alist-get 'omnigent.muted labels nil t) (and mute "1"))
        (omnigent-sessions--row-write
         id `((labels . ,labels))
         (lambda (done)
           (omnigent-transport--request
            id "PATCH" (omnigent-transport--session-path id) done
            `(("labels" .
               (("omnigent.muted" .
                 ,(if mute
                      "1"
                    "")))))))
         (lambda (status body _projects _current)
           (if (omnigent-transport-success-p status)
               (message "Session %s"
                        (if mute
                            "muted"
                          "unmuted"))
             (omnigent-sessions--error "Toggle session mute" status
                                       body)))))
    (omnigent-sessions--error "Toggle mute" nil
                              "Session is not loaded")))

(defun omnigent-sessions-rename (id title callback)
  "Rename ID to TITLE and deliver the server result to CALLBACK."
  (omnigent-sessions--row-write
   id `((title . ,title))
   (lambda (done)
     (omnigent-transport--request
      id
      "PATCH"
      (omnigent-transport--session-path id)
      done
      `(("title" . ,title))))
   (lambda (status body _projects _current)
     (funcall callback status body))))

(defun omnigent-sessions-move (id project-id &optional callback)
  "Move ID to PROJECT-ID.  An empty string unassigns it.
Pass the status and response body to CALLBACK when supplied."
  (omnigent-sessions--row-write
   id
   `((project_id
      .
      ,(unless (string-empty-p project-id)
         project-id)))
   (lambda (done)
     (omnigent-transport--request
      id
      "PATCH"
      (omnigent-transport--session-path id)
      done
      `(("project_id" . ,project-id))))
   (lambda (status body projects _current)
     (unwind-protect
         (omnigent-sessions--refresh-affected-projects projects)
       (if callback
           (funcall callback status body)
         (unless (omnigent-transport-success-p status)
           (omnigent-sessions--error "Move session" status body)))))))

(defun omnigent-sessions-reset ()
  "Forget state from the current server."
  (cl-incf omnigent-sessions--refresh-number)
  (cl-incf omnigent-sessions--project-generation)
  (setq
   omnigent-sessions--refresh-state nil
   omnigent-sessions--refresh-live-rows nil)
  (clrhash omnigent-sessions--children)
  (clrhash omnigent-sessions--child-requests)
  (clrhash omnigent-sessions--side-chats)
  (clrhash omnigent-sessions--side-chat-requests)
  (setq omnigent-sessions--watched-ids nil)
  (clrhash omnigent-sessions--missing-projects)
  (setq
   omnigent-sessions-projects nil
   omnigent-sessions--project-request nil
   omnigent-sessions--writes nil
   omnigent-sessions--project-catalog nil)
  (clrhash omnigent-sessions--project-lists)
  (clrhash omnigent-sessions--project-more)
  (mapc
   #'omnigent-transport-stop-session-updates
   omnigent-sessions--extra-updates)
  (setq omnigent-sessions--extra-updates nil)
  (when omnigent-sessions-updates
    (omnigent-transport-stop-session-updates
     omnigent-sessions-updates))
  (setq
   omnigent-sessions nil
   omnigent-sessions-truncated nil
   omnigent-sessions-updates nil
   omnigent-sessions--buffers nil))

(defun omnigent-sessions--start-updates ()
  "Start a WebSocket for session updates and refresh membership when it opens."
  (omnigent-transport-start-session-updates
   #'omnigent-sessions--frame
   (lambda (error) (omnigent-sessions--error "Session updates" error))
   (lambda ()
     (omnigent-session-refresh)
     (run-hooks 'omnigent-sessions-connect-hook))))

(defun omnigent-sessions-start ()
  "Fetch the session list and start live session updates."
  (omnigent-session-refresh)
  (setq omnigent-sessions-updates (omnigent-sessions--start-updates))
  (omnigent-sessions--watch))

(defun omnigent-sessions--filesystem-path
    (host-id path &optional after)
  "Build the filesystem request for HOST-ID, PATH, and pagination cursor AFTER."
  (let* ((base
          (concat
           "/v1/hosts/" (url-hexify-string host-id) "/filesystem"))
         (windows
          (or (string-match-p "\\`[[:alpha:]]:[/\\\\]" path)
              (string-prefix-p "\\\\" path)))
         (native
          (if windows
              (subst-char-in-string ?\\ ?/ path)
            (string-remove-prefix "/" path))))
    (concat
     base
     (unless (string-empty-p path)
       (concat
        "/"
        (mapconcat #'url-hexify-string (split-string native "/")
                   "/")))
     "?limit=1000"
     (when after
       (concat "&after=" (url-hexify-string after))))))

(defun omnigent-sessions--workspace-directories
    (host-id path callback &optional after directories)
  "Fetch directories at PATH on HOST-ID asynchronously for CALLBACK.
CALLBACK receives (STATUS DIRECTORIES), or (STATUS BODY) on failure.
AFTER and DIRECTORIES carry the cursor and entries across listing pages."
  ;; ponytail: fetch full listings; use incremental completion if large directories are slow.
  (omnigent-transport-request
   "GET" (omnigent-sessions--filesystem-path host-id path after)
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (funcall callback status body))
      ((not (omnigent-sessions--rows-p body 'data 'name 'path 'type))
       (funcall callback nil "Invalid filesystem listing response"))
      (t
       (let* ((entries (append (alist-get 'data body) nil))
              (cursor (alist-get 'path (car (last entries)))))
         (dolist (entry entries)
           (when (equal (alist-get 'type entry) "directory")
             (push entry directories)))
         (if (eq (alist-get 'has_more body) t)
             (if (or (null cursor) (equal cursor after))
                 (funcall callback
                          nil
                          "Invalid filesystem pagination")
               (omnigent-sessions--workspace-directories
                host-id path callback
                cursor directories))
           (funcall callback status (nreverse directories)))))))))

(defun omnigent-sessions--native-workspace (input)
  "Interpret INPUT as a native path on the execution host."
  (when (or (string-empty-p input)
            (file-remote-p input)
            (string-match-p "\0" input))
    (user-error
     "Choose a directory path on the execution host, not a TRAMP path"))
  (if (or (omnigent-sessions--absolute-workspace-p input)
          (string-prefix-p "~" input))
      input
    (concat "~/" input)))

(defun omnigent-sessions--absolute-workspace-p (path)
  "Return non-nil if PATH is an absolute native workspace path."
  (and (stringp path)
       (or (string-prefix-p "/" path)
           (string-prefix-p "\\\\" path)
           (string-match-p "\\`[[:alpha:]]:[/\\\\]" path))
       (not (file-remote-p path))))

(defun omnigent-sessions--check-workspace (host-id workspace callback)
  "Validate WORKSPACE on HOST-ID and return its absolute path via CALLBACK."
  (message "Checking workspace %s..." workspace)
  (omnigent-transport-request
   "GET" (omnigent-sessions--filesystem-path host-id workspace)
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "Check workspace" status body))
      ((not (omnigent-sessions--rows-p body 'data 'name 'path 'type))
       (omnigent-sessions--error
        "Check workspace" nil
        "Invalid filesystem listing response"))
      ((omnigent-sessions--absolute-workspace-p workspace)
       (funcall callback (cons host-id workspace)))
      (t
       (let* ((entry
               (cl-find-if
                #'omnigent-sessions--absolute-workspace-p
                (alist-get 'data body)
                :key
                (lambda (row) (alist-get 'path row))))
              (path (alist-get 'path entry)))
         (if path
             (let* ((native
                     (if (string-prefix-p "/" path)
                         path
                       (subst-char-in-string ?\\ ?/ path)))
                    (directory (file-name-directory native))
                    (trimmed (directory-file-name directory)))
               (funcall callback
                        (cons
                         host-id
                         (if (omnigent-sessions--absolute-workspace-p
                              trimmed)
                             trimmed
                           directory))))
           (omnigent-sessions--resolve-empty-workspace
            host-id workspace callback))))))))

(defun omnigent-sessions--resolve-empty-workspace
    (host-id workspace callback)
  "Find WORKSPACE in the parent listing on HOST-ID and call CALLBACK."
  (let* ((trimmed (directory-file-name workspace))
         (name (file-name-nondirectory trimmed))
         (parent (file-name-directory trimmed))
         (finish
          (lambda (path)
            (if (omnigent-sessions--absolute-workspace-p path)
                (funcall callback (cons host-id path))
              (omnigent-sessions--error
               "Resolve workspace" nil
               "Enter an absolute workspace path")))))
    (if (and parent (not (member name '("." ".." ""))))
        (omnigent-sessions--workspace-directories
         host-id parent
         (lambda (status entries)
           (funcall finish
                    (when (omnigent-transport-success-p status)
                      (alist-get
                       'path
                       (cl-find
                        name
                        entries
                        :test #'equal
                        :key
                        (lambda (row) (alist-get 'name row))))))))
      (funcall finish nil))))

(defun omnigent-sessions--read-workspace
    (callback &optional session fixed-host fixed-workspace)
  "Select a host and workspace asynchronously, then call CALLBACK with their cons.
Call CALLBACK with nil if the user cancels selection.
Use the sole online host, or prompt when several hosts are online.
Use SESSION as a workspace default when its host matches.
Use FIXED-HOST or FIXED-WORKSPACE when already configured.
Report discovery failures through `omnigent-sessions-error-hook'."
  (message "Reading execution hosts...")
  (let ((generation omnigent-transport--generation))
    (omnigent-transport-request
     "GET" "/v1/hosts"
     (lambda (status body)
       (omnigent-sessions--select-host
        generation callback session status body
        fixed-host fixed-workspace)))))

(defun omnigent-sessions--read-host (callback)
  "Call CALLBACK with the selected online host ID, or nil on cancellation."
  (message "Reading execution hosts...")
  (let ((generation omnigent-transport--generation))
    (omnigent-transport-request
     "GET" "/v1/hosts"
     (lambda (status body)
       (omnigent-sessions--select-host
        generation callback nil status body
        nil nil t)))))

(defun omnigent-sessions--host-choices (hosts)
  "Return completion labels and IDs for HOSTS.
Show the ID for unnamed hosts and qualify duplicate names with IDs."
  (let ((counts (make-hash-table :test #'equal)))
    (dolist (host hosts)
      (let ((name (alist-get 'name host)))
        (puthash name (1+ (gethash name counts 0)) counts)))
    (mapcar
     (lambda (host)
       (let ((name (alist-get 'name host))
             (id (alist-get 'host_id host)))
         (cons
          (cond
           ((or (null name) (string-empty-p name))
            id)
           ((> (gethash name counts) 1)
            (format "%s [%s]" name id))
           (t
            name))
          id)))
     hosts)))

(defun omnigent-sessions--disk-warning (host)
  "Return a short disk warning for online HOST, if applicable."
  (when (equal (alist-get 'status host) "online")
    (pcase (alist-get 'level (alist-get 'disk_status host))
      ("low" "Low disk space")
      ("critical" "Disk almost full"))))

(defun omnigent-sessions--select-host
    (generation
     callback
     session
     status
     body
     &optional
     fixed-host
     fixed-workspace
     host-only)
  "Present hosts from BODY after STATUS and call CALLBACK on GENERATION.
Use SESSION for context and retain FIXED-HOST and FIXED-WORKSPACE.
When HOST-ONLY is non-nil, call CALLBACK with the host ID alone."
  (cond
   ((not (omnigent-transport-success-p status))
    (omnigent-sessions--error "List hosts" status body))
   ((not (omnigent-sessions--rows-p body 'hosts 'host_id 'status))
    (omnigent-sessions--error "List hosts" nil
                              "Invalid execution host response"))
   (t
    (omnigent-workspace--remember-hosts
     generation (alist-get 'hosts body))
    (let* ((labels
            (omnigent-sessions--host-choices
             (append (alist-get 'hosts body) nil)))
           (hosts
            (cl-remove-if-not
             (lambda (host)
               (and (equal
                     (alist-get 'status host) "online")
                    (or (not fixed-host)
                        (equal
                         fixed-host (alist-get 'host_id host)))))
             (append (alist-get 'hosts body) nil)))
           (choices
            (mapcar
             (lambda (host)
               (let ((entry (rassoc (alist-get 'host_id host) labels))
                     (warning
                      (and (cdr hosts)
                           (omnigent-sessions--disk-warning host))))
                 (if warning
                     (cons
                      (format "%s [%s]" (car entry) warning)
                      (cdr entry))
                   entry)))
             hosts)))
      (if (null choices)
          (omnigent-sessions--error
           (if host-only
               "Select host"
             "Select workspace")
           "No online execution hosts")
        (let* ((choice
                (if (cdr choices)
                    (condition-case nil
                        (completing-read "Execution host: " choices
                                         nil
                                         t)
                      (quit
                       nil))
                  (caar choices)))
               (host-id (cdr (assoc choice choices)))
               (warning
                (and (not (cdr hosts))
                     (omnigent-sessions--disk-warning (car hosts))))
               (finish
                (lambda (target)
                  (funcall callback target)
                  (when (and target
                             warning
                             (= generation
                                omnigent-transport--generation))
                    (message "%s on %s" warning choice)))))
          (if (not choice)
              (funcall callback nil)
            (unless (= generation omnigent-transport--generation)
              (user-error
               "Server changed during workspace selection"))
            (cond
             (host-only
              (funcall finish host-id))
             (fixed-workspace
              (funcall finish (cons host-id fixed-workspace)))
             (t
              (message "Reading workspaces on %s..." choice)
              (omnigent-sessions--workspace-directories
               host-id ""
               (apply-partially
                #'omnigent-sessions--select-workspace
                generation host-id choice finish
                (and (equal host-id (alist-get 'host_id session))
                     session))))))))))))

(defun omnigent-sessions--select-workspace
    (generation host-id choice callback session status directories)
  "Prompt with DIRECTORIES for HOST-ID and CHOICE after successful STATUS.
Use SESSION for the workspace default.
Continue through CALLBACK after validating the path on GENERATION's server."
  (if (not (omnigent-transport-success-p status))
      (omnigent-sessions--error "List workspaces" status directories)
    (let ((cache (make-hash-table :test #'equal))
          (active t)
          workspace)
      (puthash "" directories cache)
      (unwind-protect
          (setq
           workspace
           (condition-case nil
               (omnigent-sessions--native-workspace
                (minibuffer-with-setup-hook
                    (lambda ()
                      (let ((refresh
                             (lambda (&rest _)
                               (all-completions
                                (minibuffer-contents-no-properties)
                                minibuffer-completion-table
                                minibuffer-completion-predicate))))
                        (add-hook 'after-change-functions refresh
                                  nil t)
                        (funcall refresh)))
                  (completing-read
                   (format "Workspace on %s: " choice)
                   (lambda (input predicate action)
                     (unless
                         (= generation omnigent-transport--generation)
                       (user-error
                        "Server changed during workspace selection"))
                     (cond
                      ((eq action 'metadata)
                       '(metadata (category . omnigent-workspace)))
                      ((eq (car-safe action) 'boundaries)
                       `(boundaries
                         .
                         (,(length
                            (or (file-name-directory input) ""))
                          . 0)))
                      (t
                       (let
                           ((parent
                             (or (file-name-directory input) ""))
                            (minibuffer
                             (when-let*
                                 ((window (active-minibuffer-window)))
                               (window-buffer window))))
                         (when (and (string-suffix-p "/" input)
                                    (eq
                                     (gethash parent cache 'missing)
                                     'missing))
                           (puthash parent 'pending cache)
                           (omnigent-sessions--workspace-directories
                            host-id
                            (if (string-empty-p parent)
                                ""
                              (omnigent-sessions--native-workspace
                               parent))
                            (lambda (directory-status entries)
                              (when active
                                (if (not
                                     (omnigent-transport-success-p
                                      directory-status))
                                    (progn
                                      (remhash parent cache)
                                      (omnigent-sessions--error
                                       "List directories"
                                       directory-status
                                       entries))
                                  (puthash parent entries cache)
                                  (when-let*
                                      ((window
                                        (active-minibuffer-window))
                                       ((eq
                                         (window-buffer
                                          window)
                                         minibuffer)))
                                    (with-selected-window window
                                      (when
                                          (equal
                                           parent
                                           (or
                                            (file-name-directory
                                             (minibuffer-contents-no-properties))
                                            ""))
                                        (if (and (featurep 'vertico)
                                                 (bound-and-true-p
                                                  vertico--input))
                                            (progn
                                              (setq vertico--input t)
                                              (vertico--exhibit))
                                          (run-hooks
                                           'post-command-hook))
                                        (redisplay)))))))))
                         (let ((entries
                                (gethash parent cache)))
                           (complete-with-action
                            action
                            (cons
                             (if (string-empty-p parent)
                                 "~/"
                               "")
                             (unless (eq entries 'pending)
                               (mapcar
                                (lambda (entry)
                                  (concat
                                   (alist-get 'name entry) "/"))
                                entries)))
                            (if (string-empty-p parent)
                                input
                              (file-name-nondirectory input))
                            predicate))))))
                   nil
                   nil
                   nil
                   nil
                   (alist-get 'workspace session)
                   t)))
             (quit
              nil)))
        (setq active nil))
      (if (not workspace)
          (funcall callback nil)
        (unless (= generation omnigent-transport--generation)
          (user-error "Server changed during workspace selection"))
        (omnigent-sessions--check-workspace
         host-id
         (if (string-prefix-p "/" workspace)
             (expand-file-name workspace "/")
           workspace)
         callback)))))

(defun omnigent-sessions--read-agent
    (generation
     callback &optional inherit reference return-row after agents)
  "Pass the selected agent ID on GENERATION to CALLBACK.
When INHERIT is a label, offer it and return the symbol inherit if selected.
Resolve REFERENCE as an ID or name when it is non-nil.
When RETURN-ROW is non-nil, pass the selected agent row for a choice.
AFTER and AGENTS track the cursor and rows across pages."
  (omnigent-transport-request
   "GET"
   (if after
       (concat "/v1/agents?after=" (url-hexify-string after))
     "/v1/agents")
   (lambda (status body)
     (unless (= generation omnigent-transport--generation)
       (user-error "Server changed during agent selection"))
     (cond
      ((not (omnigent-transport-success-p status))
       (omnigent-sessions--error "List agents" status body))
      ((not (omnigent-sessions--rows-p body 'data 'id 'name))
       (omnigent-sessions--error "List agents" nil
                                 "Invalid agent list response"))
      (t
       (let ((rows (append agents (alist-get 'data body) nil)))
         (if (eq (alist-get 'has_more body) t)
             (let ((next (alist-get 'last_id body)))
               (if (and (stringp next)
                        (not (string-empty-p next))
                        (not (equal after next)))
                   (omnigent-sessions--read-agent generation callback
                                                  inherit
                                                  reference
                                                  return-row
                                                  next
                                                  rows)
                 (omnigent-sessions--error
                  "List agents" nil
                  "Invalid agent list cursor")))
           (omnigent-sessions--select-agent
            callback inherit reference rows
            return-row))))))))

(defun omnigent-sessions--select-agent
    (callback inherit reference agents &optional return-row)
  "Pass the ID selected from AGENTS to CALLBACK.
Offer INHERIT when non-nil, or resolve a configured REFERENCE.
When RETURN-ROW is non-nil, pass the selected agent row for a choice."
  (let ((names (make-hash-table :test #'equal)))
    (dolist (agent agents)
      (let ((name (alist-get 'name agent)))
        (push agent (gethash name names))))
    (cond
     (reference
      (let* ((matches (gethash reference names))
             (agent
              (or (seq-find
                   (lambda (agent)
                     (equal (alist-get 'id agent) reference))
                   agents)
                  (and (= (length matches) 1) (car matches)))))
        (unless agent
          (omnigent-sessions--error
           "Create session" nil
           (if matches
               (format
                "Multiple agents named %S. Set the default to an agent ID."
                reference)
             (format "No agent matches the configured default %S."
                     reference))))
        (funcall callback
                 (if return-row
                     agent
                   (alist-get 'id agent)))))
     ((and (not inherit) (not agents))
      (omnigent-sessions--error
       "Create session" "No agents available"))
     (t
      (let ((choices
             (mapcar
              (lambda (agent)
                (let ((name (alist-get 'name agent))
                      (id (alist-get 'id agent)))
                  (cons
                   (if (or (equal name inherit)
                           (cdr (gethash name names)))
                       (format "%s [%s]" name id)
                     name)
                   (if return-row
                       agent
                     id))))
              agents)))
        (when inherit
          (push (cons inherit 'inherit) choices))
        (funcall callback
                 (condition-case nil
                     (cdr
                      (assoc
                       (completing-read "Agent: " choices
                                        nil
                                        t
                                        nil
                                        nil
                                        inherit)
                       choices))
                   (quit
                    nil))))))))

(defun omnigent-sessions--submit-create
    (generation fields &optional callback)
  "Create a session with FIELDS on GENERATION and notify CALLBACK."
  (unless (= generation omnigent-transport--generation)
    (user-error "Server changed during session creation"))
  (if (equal (alist-get 'host_type fields) "managed")
      (omnigent-transport-request
       "GET" "/v1/info"
       (lambda (status body)
         (omnigent-sessions--post-create
          fields callback
          (when
              (and
               (omnigent-transport-success-p status)
               (listp body)
               (eq
                (alist-get 'request_managed_sandbox_host_id body) t))
            (omnigent-sessions--managed-host-id)))))
    (omnigent-sessions--post-create fields callback)))

(defun omnigent-sessions--managed-host-id ()
  "Generate a UUID v4 in the server's 32-digit host ID format."
  (let ((bytes (make-vector 16 0)))
    (dotimes (index (length bytes))
      (aset bytes index (random 256)))
    (aset bytes 6 (logior #x40(logand (aref bytes 6) #x0f)))
    (aset bytes 8 (logior #x80(logand (aref bytes 8) #x3f)))
    (mapconcat (lambda (byte) (format "%02x" byte)) bytes "")))

(defun omnigent-sessions--post-create
    (fields callback &optional host-id)
  "Post creation FIELDS and notify CALLBACK.
HOST-ID is the requested ID of a new managed sandbox host."
  (let ((managed (equal (alist-get 'host_type fields) "managed"))
        payload)
    (dolist (field fields)
      (when (and (cdr field)
                 (not (eq (car field) 'excluded_pull_requests))
                 (not
                  (memq
                   (car field)
                   (if managed
                       '(host_id workspace git)
                     '(sandbox_provider
                       sandbox_profile_id
                       sandbox_profile_revision
                       workspaces
                       initial_input)))))
        (push (cons (symbol-name (car field)) (cdr field)) payload)))
    (when host-id
      (push (cons "host_id" host-id) payload))
    (omnigent-transport-request
     "POST" "/v1/sessions"
     (lambda (status body)
       (when-let* ((success (omnigent-transport-success-p status))
                   (id (and (listp body) (alist-get 'id body)))
                   ((stringp id)))
         (dolist (url (alist-get 'excluded_pull_requests fields))
           (omnigent-transport--request
            id "DELETE"
            (omnigent-transport--session-path
             id
             (concat "/pull-requests?url=" (url-hexify-string url)))
            (lambda (unlink-status unlink-body)
              (unless (omnigent-transport-success-p unlink-status)
                (omnigent-sessions--error
                 "Exclude source pull request" unlink-status
                 unlink-body))))))
       (funcall (or callback #'omnigent-sessions--created)
                status
                (if (and managed
                         (omnigent-transport-success-p status))
                    (omnigent-sessions--seed-sandbox-status body)
                  body)))
     payload)))

(defun omnigent-sessions--seed-sandbox-status (session)
  "Return a managed SESSION with initial provisioning status."
  (if (and (listp session)
           (stringp (alist-get 'id session))
           (not (alist-get 'sandbox_status session))
           (not (eq (alist-get 'runner_online session) t)))
      (cons '(sandbox_status (stage . "provisioning")) session)
    session))

(defun omnigent-sessions--created (status session)
  "Apply the confirmed creation result and open SESSION after STATUS."
  (cond
   ((not (omnigent-transport-success-p status))
    (omnigent-sessions--error "Create session" status session))
   ((not (and (listp session) (stringp (alist-get 'id session))))
    (omnigent-sessions--error "Create session" nil
                              "Invalid created session response"))
   (t
    (when (< omnigent-transport-session-limit 1000)
      (setq omnigent-transport-session-limit
            (1+ (max 1 omnigent-transport-session-limit))))
    (unwind-protect
        (let ((id (alist-get 'id session)))
          (omnigent-sessions--refresh-affected-projects
           (omnigent-sessions--confirmed-row
            id (omnigent-sessions--list-fields session)
            t)))
      (if omnigent-sessions-open-hook
          (run-hook-with-args 'omnigent-sessions-open-hook session)
        (message
         "Session created; conversation view is not available yet"))))))

(defun omnigent-sessions-fork (id options callback)
  "Fork session ID with OPTIONS and call CALLBACK with status and body.
OPTIONS is an alist of server fork options, or nil for the defaults."
  (omnigent-transport--request
   id "POST"
   (concat (omnigent-transport--session-path id) "/fork") callback
   (or options (make-hash-table :test 'equal))))

(defun omnigent-sessions-launch-fork (id host workspace git callback)
  "Launch fork ID on HOST in WORKSPACE and call CALLBACK with status and body.
When GIT is non-nil, send it as the worktree options alist."
  (omnigent-transport--request
   id
   "POST"
   (format "/v1/hosts/%s/runners" (url-hexify-string host))
   callback
   (append
    `(("session_id" . ,id) ("workspace" . ,workspace))
    (when git
      `(("git" . ,git))))))

(defun omnigent-sessions-move-host
    (session host workspace provider callback)
  "Move SESSION to HOST or a new sandbox on PROVIDER.
WORKSPACE is a native directory for HOST or an optional repository for
PROVIDER.  Call CALLBACK with status and body at the first failure or
after launch.  Releasing a runner does not stop its process."
  (let* ((id (alist-get 'id session))
         (path (omnigent-transport--session-path id)))
    (cl-labels
     ((launch
       (status body)
       (cond
        ((not (omnigent-transport-success-p status))
         (funcall callback status body))
        (provider
         (omnigent-transport--request
          id "POST" (concat path "/managed-host") callback
          (append
           `((sandbox_provider . ,provider))
           (when workspace
             `((workspace . ,workspace))))))
        (t
         (omnigent-sessions-launch-fork
          id host workspace nil callback))))
      (release
       (status body)
       (if (omnigent-transport-success-p status)
           (omnigent-transport--request
            id "PATCH" path #'launch '(("runner_id" . "")))
         (funcall callback status body))))
     (cond
      ((not (alist-get 'runner_id session))
       (launch 200 nil))
      ((eq (alist-get 'host_online session) :json-false)
       (release 200 nil))
      (t
       (omnigent-transport--request
        id "POST" (concat path "/events") #'release
        `(("type" . "stop_session")
          ("data" . ,(make-hash-table)))))))))

(defun omnigent-sessions-side-chat (id callback)
  "Fork a private side chat from ID and attach it to the source runner.
Call CALLBACK with (STATUS BODY).  On success, BODY is the forked session.
The source session must have a connected runner."
  (omnigent-transport--request
   id "GET"
   (concat
    (omnigent-transport--session-path id) "?include_items=false")
   (lambda (status source)
     (let ((runner
            (and (listp source) (alist-get 'runner_id source))))
       (cond
        ((not (omnigent-transport-success-p status))
         (funcall callback status source))
        ((or (eq (alist-get 'runner_online source) :json-false)
             (not
              (and (stringp runner) (not (string-empty-p runner)))))
         (funcall callback nil "Reconnect the source session first"))
        (t
         (omnigent-sessions-fork
          id '(("side_chat" . t) ("title" . "Side chat"))
          (lambda (fork-status session)
            (let ((child
                   (and (listp session) (alist-get 'id session))))
              (cond
               ((not (omnigent-transport-success-p fork-status))
                (funcall callback fork-status session))
               ((not
                 (and (stringp child) (not (string-empty-p child))))
                (funcall callback nil "Invalid side chat response"))
               (t
                (omnigent-transport--request
                 child
                 "PATCH"
                 (omnigent-transport--session-path child)
                 (lambda (bind-status body)
                   (funcall callback
                            bind-status
                            (if (omnigent-transport-success-p
                                 bind-status)
                                session
                              body)))
                 `(("runner_id" . ,runner))))))))))))))

(defun omnigent-sessions--mutate-ordered (order mutate callback)
  "Call MUTATE on each ID in ORDER and pass the final result to CALLBACK.
Stop at the first failure. Refresh projects affected by confirmed writes."
  (let (projects)
    (cl-labels
     ((next
       (remaining)
       (funcall mutate
                (car remaining)
                (lambda (status body &optional affected-projects)
                  (setq projects (append affected-projects projects))
                  (if (and (cdr remaining)
                           (omnigent-transport-success-p status))
                      (next (cdr remaining))
                    (unwind-protect
                        (omnigent-sessions--refresh-affected-projects
                         (delete-dups projects))
                      (funcall callback status body)))))))
     (next order))))

(defun omnigent-sessions--mutate-subtree
    (id mutate callback &optional prepare)
  "Discover ID's subtree, then call MUTATE on each ID, descendants first.
Pass the first failure or the selected session's result to CALLBACK.
When PREPARE is supplied, pass it the ordered IDs and write continuation."
  (let ((pending (list id))
        (seen (make-hash-table :test 'equal))
        order)
    (puthash id t seen)
    (cl-labels
     ((write-next
       ()
       (omnigent-sessions--mutate-ordered order mutate callback))
      (read-next
       ()
       (if pending
           (let ((session (pop pending)))
             (push session order)
             (read-page session nil))
         (if prepare
             (funcall prepare order #'write-next)
           (write-next))))
      (read-page
       (session cursors)
       (omnigent-transport-list-child-sessions
        session
        (lambda (status body)
          (cond
           ((not (omnigent-transport-success-p status))
            (funcall callback status body))
           ((not (omnigent-sessions--rows-p body 'data 'id))
            (funcall callback nil "Invalid child session list"))
           (t
            (seq-doseq (row (alist-get 'data body))
              (let ((child (alist-get 'id row)))
                (unless (gethash child seen)
                  (puthash child t seen)
                  (push child pending))))
            (if (eq (alist-get 'has_more body) t)
                (let ((cursor (alist-get 'last_id body)))
                  (if (and (stringp cursor)
                           (not (string-empty-p cursor))
                           (not (member cursor cursors)))
                      (read-page session (cons cursor cursors))
                    (funcall callback
                             nil
                             "Invalid child session pagination")))
              (read-next)))))
        (car cursors))))
     (read-next))))

(defun omnigent-sessions--write-archive
    (id archived done &optional delete-worktree)
  "Write ARCHIVED for ID, update its row, and pass the result to DONE.
Non-nil DELETE-WORKTREE requests worktree removal."
  (omnigent-sessions--row-write
   id
   `((archived
      .
      ,(if archived
           t
         :json-false)))
   (lambda (callback)
     (if delete-worktree
         (omnigent-transport-set-session-archived
          id archived callback t)
       (omnigent-transport-set-session-archived
        id archived callback)))
   (lambda (status body projects current)
     (when (and current
                archived
                (omnigent-transport-success-p status))
       (omnigent-sessions--close-conversation id))
     (funcall done status body projects))
   t))

(defun omnigent-sessions-toggle-archive (id callback &optional record)
  "Toggle ID's server archive state and apply it to all descendants.
CALLBACK receives the HTTP status and response body.  When RECORD is
non-nil, the success body contains the prior states of changed sessions
as an alist of session IDs and archive booleans in descendant-first order."
  (omnigent-transport-get-session
   id
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (funcall callback status body))
      ((not
        (and (listp body)
             (memq (alist-get 'archived body) '(t :json-false))))
       (funcall callback nil "Invalid session archive state"))
      (t
       (let* ((archived (not (eq (alist-get 'archived body) t)))
              (check-cleanup
               (and archived
                    omnigent-session-use-random-worktree
                    omnigent-remove-worktree-if-archive))
              (worktrees (make-hash-table :test 'equal))
              cleanup-supported
              previous)
         (cl-labels
          ((collect
            (session row)
            (let ((state (alist-get 'archived row)))
              (unless (eq archived (eq state t))
                (when record
                  (push (cons session state) previous))
                (let ((branch (alist-get 'git_branch row)))
                  (when (and cleanup-supported
                             (stringp branch)
                             (not (string-empty-p branch)))
                    (puthash session t worktrees))))))
           (record-next
            (order write)
            (let ((session (car order)))
              (if (equal session id)
                  (progn
                    (collect id body)
                    (funcall write))
                (omnigent-transport-get-session
                 session
                 (lambda (status child)
                   (cond
                    ((not (omnigent-transport-success-p status))
                     (funcall callback status child))
                    ((and (listp child)
                          (memq
                           (alist-get 'archived child)
                           '(t :json-false)))
                     (collect session child)
                     (record-next (cdr order) write))
                    (t
                     (funcall callback
                              nil
                              "Invalid child archive state"))))))))
           (prepare
            (order write)
            (if check-cleanup
                (omnigent-transport-request
                 "GET" "/v1/info"
                 (lambda (status info)
                   (setq cleanup-supported
                         (and (omnigent-transport-success-p status)
                              (listp info)
                              (eq
                               (alist-get
                                'archive_worktree_cleanup info)
                               t)))
                   (if (or record cleanup-supported)
                       (record-next order write)
                     (funcall write))))
              (record-next order write))))
          (omnigent-sessions--mutate-subtree
           id
           (lambda (session done)
             (omnigent-sessions--write-archive
              session archived done
              (gethash session worktrees)))
           (lambda (status body)
             (funcall
              callback
              status
              (if (and record (omnigent-transport-success-p status))
                  (nreverse previous)
                body)))
           (when (or record check-cleanup)
             #'prepare)))))))))

(defun omnigent-sessions-restore-archive (states callback)
  "Restore each session's prior archive state in STATES.
Pass the HTTP status and response body to CALLBACK."
  (omnigent-sessions--mutate-ordered
   states
   (lambda (entry done)
     (omnigent-sessions--write-archive
      (car entry) (eq (cdr entry) t) done))
   callback))

(defun omnigent-sessions-delete (id callback)
  "Delete session ID and all its descendants.
CALLBACK receives the HTTP status and response body.
Confirm removal of managed worktrees and local branches before calling."
  (omnigent-sessions--mutate-subtree
   id
   (lambda (session done)
     (omnigent-transport-delete-session
      session
      (lambda (status body)
        (let (projects)
          (when (omnigent-transport-success-p status)
            (setq projects
                  (omnigent-sessions--confirmed-row session nil))
            (omnigent-sessions--close-conversation session)
            (remhash session omnigent-session--pull-requests)
            (remhash session omnigent-session--pull-requests-pending)
            (remhash session omnigent-session--resource-checked))
          (funcall done status body projects)))
      t))
   callback))

;;; Session list presentation

(defvar omnigent-session--visiting nil
  "ID of the conversation selected in a visible window.")

(defvar omnigent-session--last-visits (make-hash-table :test 'equal)
  "Map session IDs to their last visit end times or the symbol `unread'.")

(defface omnigent-status-running
  '((t :inherit font-lock-keyword-face))
  "Face for work in progress."
  :group 'omnigent)
(defface omnigent-status-succeeded '((t :inherit success))
  "Face for successful results."
  :group 'omnigent)
(defface omnigent-status-failed '((t :inherit error))
  "Face for failures."
  :group 'omnigent)
(defface omnigent-status-attention '((t :inherit warning))
  "Face for requests for user action."
  :group 'omnigent)
(defface omnigent-status-inactive '((t :inherit shadow))
  "Face for inactive items."
  :group 'omnigent)
(defface omnigent-session-unread '((t :inherit success))
  "Face for unread sessions."
  :group 'omnigent)
(defface omnigent-session-failed
  '((t :inherit omnigent-status-failed))
  "Face for failed sessions."
  :group 'omnigent)
(defface omnigent-session-idle '((t :inherit default))
  "Face for idle sessions."
  :group 'omnigent)
(defface omnigent-session-archived
  '((t :inherit omnigent-status-inactive))
  "Face for archived sessions."
  :group 'omnigent)
(defface omnigent-pr-resolved '((t :inherit shadow :strike-through t))
  "Face for merged and closed pull requests."
  :group 'omnigent)
(defface omnigent-session-attention
  '((t :inherit omnigent-status-attention))
  "Face for pending requests on project headings and session rows."
  :group 'omnigent)

(define-fringe-bitmap
  'omnigent-session-exclamation
  [#x18 #x18 #x18 #x18 #x18 #x00 #x18 #x18]
  nil
  8
  'center)

(define-fringe-bitmap 'omnigent-session-dot [#x18 #x3c #x3c #x18]
  nil
  8
  'center)

(defun omnigent-session--fringe-p ()
  "Return non-nil if the session list can display a left fringe."
  (if-let* ((window (get-buffer-window (current-buffer) t)))
      (and (display-graphic-p (window-frame window))
           (>= (car (window-fringes window)) 8))
    (and (display-graphic-p)
         (>= (or (frame-parameter nil 'left-fringe) 8) 8))))

(defun omnigent-session--put-fringe-marker (start bitmap face)
  "Display BITMAP with FACE in the left fringe at START."
  (let ((overlay (make-overlay start (1+ start))))
    (overlay-put overlay 'evaporate t)
    (overlay-put
     overlay 'before-string
     (propertize " " 'display (list 'left-fringe bitmap face)))))

(defface omnigent-session-project
  '((t :inherit font-lock-keyword-face :weight normal))
  "Face for project headings."
  :group 'omnigent)

(defun omnigent-session--session-face (session)
  "Return the face for SESSION."
  (cond
   ((eq (alist-get 'archived session) t)
    'omnigent-session-archived)
   ((or (equal (alist-get 'status session) "failed")
        (and (not (alist-get 'status session))
             (not (eq (alist-get 'busy session) t))
             (equal
              (alist-get 'current_task_status session) "failed")))
    'omnigent-session-failed)
   (t
    'omnigent-session-idle)))

(defconst omnigent--busy-frames ["|" "/" "-" "\\"]
  "Frames for the conversation and session list spinners.")

(defconst omnigent--busy-interval 0.15
  "Seconds between frames of a busy spinner.")

(defvar-local omnigent-session--busy-overlays nil
  "Spinner overlays for the visible busy session rows.")

(defvar-local omnigent-session--busy-timer nil
  "Timer that animates the session list spinners.")

(defvar-local omnigent-session--busy-frame 0
  "Index of the current session list spinner frame.")

(defun omnigent-session--busy-p (session)
  "Return non-nil when SESSION needs a busy indicator."
  (let ((status (alist-get 'status session)))
    (and (not (eq (alist-get 'archived session) t))
         (or (member status '("running" "waiting"))
             (and (not status) (eq (alist-get 'busy session) t))))))

(defun omnigent-session--busy-tick (buffer)
  "Advance the session list spinners in BUFFER."
  (with-current-buffer buffer
    (setq omnigent-session--busy-frame
          (mod
           (1+ omnigent-session--busy-frame)
           (length omnigent--busy-frames)))
    (dolist (overlay omnigent-session--busy-overlays)
      (overlay-put
       overlay 'display
       (aref omnigent--busy-frames omnigent-session--busy-frame)))))

(defun omnigent-session--busy-stop ()
  "Stop the session list spinner timer and remove its overlays."
  (when omnigent-session--busy-timer
    (cancel-timer omnigent-session--busy-timer)
    (setq omnigent-session--busy-timer nil))
  (mapc #'delete-overlay omnigent-session--busy-overlays)
  (setq
   omnigent-session--busy-overlays nil
   omnigent-session--busy-frame 0))

(defun omnigent-session--update-time (session)
  "Return the update time for SESSION, or nil if it is unavailable."
  (when-let* ((updated-at (alist-get 'updated_at session)))
    (if (numberp updated-at)
        updated-at
      (ignore-errors
        (date-to-time updated-at)))))

(defun omnigent-session--project-muted-p (id)
  "Return non-nil when project ID is muted."
  (and id
       (eq
        (alist-get
         'muted
         (alist-get
          'config
          (cl-find
           id
           omnigent-sessions-projects
           :key
           (lambda (row) (alist-get 'id row))
           :test #'equal)))
        t)))

(defun omnigent-session--muted-p (session)
  "Return non-nil when SESSION or its project is muted."
  (or (alist-get 'omnigent.muted (alist-get 'labels session))
      (omnigent-session--project-muted-p
       (alist-get 'project_id session))))

(defun omnigent-session--updated-since-visit-p (session)
  "Return non-nil if SESSION is marked unread or has an unvisited update."
  (let* ((id (alist-get 'id session))
         (visit (gethash id omnigent-session--last-visits)))
    (or (eq visit 'unread)
        (and visit
             (not (omnigent-session--muted-p session))
             (not (equal id omnigent-session--visiting))
             (when-let* ((updated
                          (omnigent-session--update-time session)))
               (time-less-p visit updated))))))

(defun omnigent-session--session-id-at-point ()
  "Return the session ID for the session or linked PR at point."
  (let ((start (line-beginning-position)))
    (or (get-text-property start 'omnigent-session-id)
        (car (get-text-property start 'omnigent-session-resource)))))

(defvar-local omnigent-session--folded-projects nil)

(defvar-local omnigent-session--expanded-sessions nil
  "Session IDs whose branches are expanded.")

(defvar-local omnigent-session--family-members nil
  "Map displayed family representative IDs to their sibling rows.")

(defun omnigent-session--family-roots (sessions)
  "Return the roots in project SESSIONS and record their family members."
  (let ((families (make-hash-table :test 'equal))
        (nested (make-hash-table :test 'equal)))
    (dolist (session sessions)
      (when-let* ((family (alist-get 'family session))
                  (id (alist-get 'id family)))
        (push session (gethash id families))))
    (maphash
     (lambda (_ rows)
       (when (cdr rows)
         (setq rows (nreverse rows))
         (let* ((representative-id
                 (alist-get
                  'representative_id (alist-get 'family (car rows))))
                (representative
                 (or (seq-find
                      (lambda (row)
                        (equal (alist-get 'id row) representative-id))
                      rows)
                     (car rows)))
                (members (delq representative rows)))
           (puthash
            (alist-get 'id representative)
            members
            omnigent-session--family-members)
           (dolist (member members)
             (puthash (alist-get 'id member) t nested)))))
     families)
    (seq-remove
     (lambda (row) (gethash (alist-get 'id row) nested)) sessions)))

(defun omnigent-session--display-children (id)
  "Return the family members, subagents, and side chats under session ID."
  (append
   (and omnigent-session--family-members
        (gethash id omnigent-session--family-members))
   (append
    (omnigent-sessions-children id)
    (gethash id omnigent-sessions--side-chats))))

(defun omnigent-session--session-pending-p (session)
  "Return non-nil if SESSION has a current pending elicitation."
  (let ((count (alist-get 'pending_elicitations_count session)))
    (and (numberp count)
         (> count 0)
         (or (not (alist-get 'parent_session_id session))
             (member
              (alist-get 'id session)
              omnigent-sessions--watched-ids)))))

(defun omnigent-session--descendant-pending-p (session)
  "Return non-nil if a descendant of SESSION has a pending elicitation."
  (seq-some
   (lambda (child)
     (or (omnigent-session--session-pending-p child)
         (omnigent-session--descendant-pending-p child)))
   (omnigent-session--display-children (alist-get 'id session))))

(defun omnigent-session--project-at-point ()
  "Return the project key on the heading at point."
  (get-text-property
   (line-beginning-position) 'omnigent-session-project))

(defun omnigent-session--row-key ()
  "Return the identity of the row that contains point."
  (let ((start (line-beginning-position)))
    (or (get-text-property start 'omnigent-session-resource)
        (when-let* ((id
                     (get-text-property start 'omnigent-session-id)))
          (cons 'session id))
        (when-let* ((project (omnigent-session--project-at-point)))
          (cons 'project project)))))

(defun omnigent-session--row-preferences ()
  "Return the current row, following rows, then preceding rows in reverse order."
  (save-excursion
    (let ((start (line-beginning-position))
          before
          after)
      (goto-char (point-min))
      (while (not (eobp))
        (when-let* ((key (omnigent-session--row-key)))
          (if (< (point) start)
              (push key before)
            (push key after)))
        (forward-line 1))
      (nconc (nreverse after) before))))

(defun omnigent-session-render ()
  "Render the session list and restore point to the best surviving row."
  (when-let* ((buffer (get-buffer "*omnigent-sessions*")))
    (with-current-buffer buffer
      (let* ((window-rows
              (list (cons nil (omnigent-session--row-preferences))))
             (inhibit-read-only t)
             (sessions
              (sort (copy-sequence (omnigent-sessions-visible))
                    (lambda (a b)
                      (let ((left-archived
                             (eq (alist-get 'archived a) t))
                            (right-archived
                             (eq (alist-get 'archived b) t))
                            (left (alist-get 'updated_at a))
                            (right (alist-get 'updated_at b)))
                        (if (not (eq left-archived right-archived))
                            (not left-archived)
                          (if (and (numberp left) (numberp right))
                              (> left right)
                            (string>
                             (format "%s" (or left ""))
                             (format "%s" (or right ""))))))))))
        (dolist (window (get-buffer-window-list buffer nil t))
          (unless (eq window (selected-window))
            (save-excursion
              (goto-char (window-point window))
              (push (cons window (omnigent-session--row-preferences))
                    window-rows))))
        (mapc #'delete-overlay omnigent-session--busy-overlays)
        (setq omnigent-session--busy-overlays nil)
        (erase-buffer)
        (setq omnigent-session--family-members
              (make-hash-table :test 'equal))
        (let ((line-width
               (if-let* ((window (get-buffer-window buffer t)))
                   (window-body-width window)
                 (frame-width))))
          (let ((groups (make-hash-table :test 'equal))
                (keys
                 (mapcar
                  (lambda (row) (alist-get 'id row))
                  omnigent-sessions-projects)))
            (dolist (session sessions)
              (let ((key (omnigent-sessions-project-key session)))
                (push session (gethash key groups))
                (unless (or (eq key 'unassigned) (member key keys))
                  (setq keys (append keys (list key))))))
            (dolist (key
                     (append
                      (cl-remove-if-not
                       (lambda (key)
                         (or (gethash key groups)
                             (gethash
                              key omnigent-sessions--project-lists)))
                       keys)
                      (when (or (gethash 'unassigned groups)
                                (gethash
                                 'unassigned
                                 omnigent-sessions--project-lists))
                        '(unassigned))))
              (let* ((folded
                      (member key omnigent-session--folded-projects))
                     (roots
                      (omnigent-session--family-roots
                       (nreverse (gethash key groups))))
                     last-session
                     (start (point))
                     (pending
                      (and folded
                           (seq-some
                            #'omnigent-session--descendant-pending-p
                            roots)))
                     (fringe (omnigent-session--fringe-p))
                     (name
                      (if (eq key 'unassigned)
                          "Unassigned"
                        (or (alist-get
                             'name
                             (cl-find
                              key
                              omnigent-sessions-projects
                              :key
                              (lambda (row) (alist-get 'id row))
                              :test #'equal))
                            key))))
                (insert
                 (propertize (concat
                              (if folded
                                  "▸ "
                                "▾ ")
                              (if (and pending (not fringe))
                                  "! "
                                "")
                              (if (omnigent-session--project-muted-p
                                   key)
                                  "[muted] "
                                "")
                              (replace-regexp-in-string
                               "[\n\r]" " " name)
                              "\n")
                             'omnigent-session-project
                             key
                             'face
                             'omnigent-session-project))
                (when (and pending (not fringe))
                  (put-text-property
                   (+ start 2)
                   (+ start 3)
                   'face
                   'omnigent-session-attention))
                (when (and pending fringe)
                  (omnigent-session--put-fringe-marker
                   start
                   'omnigent-session-exclamation
                   'omnigent-session-attention))
                (unless folded
                  (dolist (session roots)
                    (setq last-session session)
                    (omnigent-session--insert-session-row
                     session line-width 1 key))
                  (when (if-let*
                            ((entry
                              (gethash
                               key omnigent-sessions--project-lists)))
                            (nth 2 entry)
                          (eq
                           (gethash
                            key omnigent-sessions--project-more)
                           t))
                    (insert
                     (propertize "  ...\n"
                                 'face
                                 (when (eq
                                        (alist-get
                                         'archived last-session)
                                        t)
                                   'omnigent-session-archived)))))))))
        (cond
         ((not omnigent-session--busy-overlays)
          (omnigent-session--busy-stop))
         ((not omnigent-session--busy-timer)
          (add-hook 'kill-buffer-hook #'omnigent-session--busy-stop
                    nil
                    t)
          (add-hook
           'change-major-mode-hook #'omnigent-session--busy-stop
           nil t)
          (setq omnigent-session--busy-timer
                (run-at-time omnigent--busy-interval
                             omnigent--busy-interval
                             #'omnigent-session--busy-tick
                             buffer))))
        (let ((positions (make-hash-table :test 'equal)))
          (goto-char (point-min))
          (while (not (eobp))
            (when-let* ((key (omnigent-session--row-key)))
              (puthash key (point) positions))
            (forward-line 1))
          (dolist (entry window-rows)
            (let ((window (car entry))
                  (position
                   (or (seq-some
                        (lambda (key)
                          (gethash key positions))
                        (cdr entry))
                       (point-min))))
              (if window
                  (set-window-point window position)
                (goto-char position)))))))))

(defvar omnigent-session--pull-requests (make-hash-table :test 'equal)
  "Linked pull requests by session ID.")

(defun omnigent-session--owned-pull-requests (session)
  "Return linked PRs for SESSION unless it is a side chat."
  (unless (alist-get 'omnigent-side-chat session)
    (gethash
     (alist-get 'id session) omnigent-session--pull-requests)))

(defun omnigent-session--descendant-has-pr-p (id url)
  "Return non-nil if a descendant of session ID links to URL."
  (seq-some
   (lambda (child)
     (let ((child-id (alist-get 'id child)))
       (or (seq-some
            (lambda (pr) (equal url (alist-get 'url pr)))
            (omnigent-session--owned-pull-requests child))
           (omnigent-session--descendant-has-pr-p child-id url))))
   (omnigent-session--display-children id)))

(defun omnigent-session--display-pull-requests (session)
  "Return pull requests for SESSION that no descendant links to."
  (seq-remove
   (lambda (pr)
     (omnigent-session--descendant-has-pr-p
      (alist-get 'id session) (alist-get 'url pr)))
   (omnigent-session--owned-pull-requests session)))

(defun omnigent-session--session-branch-p (id)
  "Return non-nil when ID has displayed descendants or linked PRs."
  (or (omnigent-session--display-children id)
      (and (gethash id omnigent-session--pull-requests)
           (not
            (alist-get
             'omnigent-side-chat (omnigent-sessions-row id))))))

(defun omnigent-session--open-resource-button (button)
  "Open the session resource represented by BUTTON."
  (save-excursion
    (goto-char (button-start button))
    (omnigent-session-open-at-point)))

(defun omnigent-session--insert-resource-row
    (id target label indent width project face)
  "Insert LABEL for ID and TARGET at INDENT within WIDTH under PROJECT.
Use FACE for the PR state and preserve the check result face."
  (let ((start (point)))
    (insert (make-string indent ?\s))
    (insert-text-button (truncate-string-to-width
                         (replace-regexp-in-string "[\n\r]" " " label)
                         (max 1 (- width indent))
                         nil nil "…")
                        'action
                        #'omnigent-session--open-resource-button
                        'follow-link
                        t
                        'face
                        face)
    (when-let* ((offset
                 (text-property-not-all 0 (length label) 'face nil
                                        label))
                (end (next-single-property-change offset 'face label))
                (begin (+ start indent offset))
                ((< begin (point))))
      (put-text-property
       begin
       (min (point) (+ start indent end))
       'face
       (get-text-property offset 'face label)))
    (insert "\n")
    (add-text-properties
     start (point)
     (list
      'omnigent-session-resource
      (cons id target)
      'omnigent-session-project-id
      project))))

(defun omnigent-session--insert-session-row
    (session line-width depth project)
  "Insert SESSION and its unfolded rows within LINE-WIDTH at DEPTH in PROJECT."
  (let* ((start (point))
         (id (alist-get 'id session))
         (children (omnigent-session--display-children id))
         (branch
          (or children
              (omnigent-session--owned-pull-requests session)))
         (folded
          (and branch
               (not (member id omnigent-session--expanded-sessions))))
         (indent (* 2 depth))
         (pending
          (or (omnigent-session--session-pending-p session)
              (and folded
                   (omnigent-session--descendant-pending-p session))))
         (busy (omnigent-session--busy-p session))
         (prefix-width
          (+ indent 2
             (if busy
                 2
               0)))
         (title (alist-get 'title session))
         (state-face (omnigent-session--session-face session))
         (failure
          (if (eq state-face 'omnigent-session-failed)
              "[failed] "
            ""))
         (age (omnigent--session-age (alist-get 'updated_at session)))
         (updated
          (and (eq state-face 'omnigent-session-idle)
               (not pending)
               (not busy)
               (not (eq (alist-get 'busy session) t))
               (omnigent-session--updated-since-visit-p session)))
         (fringe (omnigent-session--fringe-p))
         (face
          (cond
           (pending
            'omnigent-session-attention)
           (updated
            'omnigent-session-unread)
           (t
            state-face)))
         (updated-at
          (cond
           (fringe
            age)
           (pending
            (if age
                (concat "! " age)
              "!"))
           (updated
            (if age
                (concat "• " age)
              "•"))
           (t
            age)))
         (title
          (if (and (stringp title) (not (string-empty-p title)))
              (replace-regexp-in-string "[\n\r]" " " title)
            (if (alist-get 'omnigent-side-chat session)
                "Side chat"
              "Untitled"))))
    (insert (make-string indent ?\s))
    (insert
     (cond
      ((not branch)
       "  ")
      (folded
       "▸ ")
      (t
       "▾ ")))
    (when busy
      (insert (aref omnigent--busy-frames 0) " ")
      (let ((overlay (make-overlay (- (point) 2) (1- (point)) nil t)))
        (overlay-put overlay 'omnigent-session-busy t)
        (overlay-put overlay 'face 'omnigent-status-running)
        (overlay-put
         overlay 'display
         (aref omnigent--busy-frames omnigent-session--busy-frame))
        (push overlay omnigent-session--busy-overlays)))

    (insert failure)
    (insert
     (truncate-string-to-width (if (omnigent-session--muted-p session)
                                   (concat "[muted] " title)
                                 title)
                               (max 1
                                    (- line-width prefix-width
                                       (string-width failure)
                                       (if updated-at
                                           (+ 1
                                              (string-width
                                               updated-at))
                                         0)))
                               nil nil "…"))
    (when updated-at
      (insert
       (propertize " "
                   'display
                   `(space
                     :align-to (- right ,(string-width updated-at)))))
      (insert updated-at))
    (insert "\n")
    (add-text-properties
     start (point)
     (list
      'omnigent-session-id
      id
      'omnigent-session-project-id
      project
      'face
      face))
    (when (and fringe (or pending updated))
      (omnigent-session--put-fringe-marker
       start
       (if pending
           'omnigent-session-exclamation
         'omnigent-session-dot)
       face))
    (unless folded
      (dolist (pr (omnigent-session--display-pull-requests session))
        (let* ((state (downcase (or (alist-get 'state pr) "")))
               (status
                (cond
                 ((and (equal state "open")
                       (eq (alist-get 'is_draft pr) t))
                  "draft")
                 ((not (string-empty-p state))
                  state)))
               (checks
                (and (equal state "open") (alist-get 'checks pr)))
               (face
                (pcase status
                  ("draft" 'omnigent-status-inactive)
                  ((or "merged" "closed") 'omnigent-pr-resolved)
                  (_ 'link))))
          (omnigent-session--insert-resource-row
           id (alist-get 'url pr)
           (concat
            (format "PR #%s" (alist-get 'number pr))
            (when status
              (if checks
                  (concat
                   " [" status " · "
                   (propertize (concat "checks " checks)
                               'face
                               (pcase checks
                                 ("failed" 'omnigent-status-failed)
                                 ("running" 'omnigent-status-running)
                                 ("passed" 'omnigent-status-succeeded)
                                 (_ face)))
                   "]")
                (format " [%s]" status))))
           (+ indent 4) line-width project face)))
      (dolist (child children)
        (omnigent-session--insert-session-row
         child line-width (1+ depth) project)))))


;;; Connection and selection

(defvar omnigent-session--pull-requests-pending
  (make-hash-table :test 'equal))
(defvar omnigent-session--resource-checked
  (make-hash-table :test 'equal))

(defconst omnigent-session--resource-refresh-interval 30
  "Minimum seconds between automatic sidebar PR checks for a session.")

(defvar omnigent-session--resource-timer nil
  "Timer that refreshes PRs while the sidebar is visible.")

(defun omnigent-session--stop-resource-timer ()
  "Stop the sidebar PR refresh timer."
  (when omnigent-session--resource-timer
    (cancel-timer omnigent-session--resource-timer)
    (setq omnigent-session--resource-timer nil)))

(defun omnigent-session--refresh-pr-checks (id pr)
  "Fetch check results for GitHub PR in session ID."
  (let ((url (alist-get 'url pr)))
    (omnigent-transport--request
     id "GET"
     (omnigent-transport--session-path
      id (concat "/resources/github?pr_url=" (url-hexify-string url)))
     (lambda (status body)
       (when (memq pr (gethash id omnigent-session--pull-requests))
         (let* ((details
                 (and (omnigent-transport-success-p status)
                      (alist-get 'pr body)))
                (checks
                 (when (and (equal url (alist-get 'url details))
                            (eq
                             (alist-get 'checks_supported details) t))
                   (alist-get 'checks details)))
                (result
                 (when checks
                   (cond
                    ((> (alist-get 'failing checks 0) 0)
                     "failed")
                    ((> (alist-get 'pending checks 0) 0)
                     "running")
                    ((and (> (alist-get 'passing checks 0) 0)
                          (= (alist-get 'cancelled checks 0) 0))
                     "passed")))))
           (unless (equal result (alist-get 'checks pr))
             (setf (alist-get 'checks pr) result)
             (omnigent-session-render))))))))

(defun omnigent-session--pull-request-page
    (id token entries &optional after)
  "Fetch ID's PR page after AFTER, accumulating ENTRIES for TOKEN."
  (omnigent-transport--request
   id "GET"
   (omnigent-transport--session-path
    id
    (concat
     "/pull-requests"
     (when after
       (concat "?after=" (url-hexify-string after)))))
   (lambda (status body)
     (when (eq
            token
            (gethash id omnigent-session--pull-requests-pending))
       (let ((data (alist-get 'data body))
             (cursor (alist-get 'last_id body)))
         (if (and (omnigent-transport-success-p status)
                  (vectorp data)
                  (eq (alist-get 'has_more body) t)
                  (stringp cursor)
                  (not (equal cursor after)))
             (omnigent-session--pull-request-page id token
                                                  (append
                                                   entries data nil)
                                                  cursor)
           (remhash id omnigent-session--pull-requests-pending)
           (when (and (omnigent-transport-success-p status)
                      (vectorp data)
                      (not (eq (alist-get 'has_more body) t)))
             (let* ((previous
                     (gethash id omnigent-session--pull-requests))
                    (prs
                     (cl-remove-if-not
                      (lambda (pr)
                        (let ((url (alist-get 'url pr)))
                          (and (stringp url)
                               (string-match-p "\\`https?://" url))))
                      (mapcar
                       (lambda (pr)
                         (mapcar
                          (lambda (key) (assq key pr))
                          '(url number state is_draft provider)))
                       (append entries data nil))))
                    (check-prs
                     (seq-filter
                      (lambda (pr)
                        (and (equal
                              (alist-get 'provider pr) "github")
                             (equal
                              (downcase
                               (or (alist-get 'state pr) ""))
                              "open")))
                      prs)))
               (dolist (pr check-prs)
                 (let ((old
                        (seq-find
                         (lambda (entry)
                           (equal
                            (alist-get 'url entry)
                            (alist-get 'url pr)))
                         previous)))
                   (nconc
                    pr
                    (list (cons 'checks (alist-get 'checks old))))))
               (puthash id prs omnigent-session--pull-requests)
               (unless (equal prs previous)
                 (omnigent-session-render))
               (dolist (pr check-prs)
                 (omnigent-session--refresh-pr-checks id pr))))))))))

(defun omnigent-session--refresh-pull-requests (id)
  "Refresh ID's linked PRs unless a request is already in flight."
  (unless (gethash id omnigent-session--pull-requests-pending)
    (let ((token (make-symbol "pull-requests")))
      (puthash id token omnigent-session--pull-requests-pending)
      (condition-case nil
          (omnigent-session--pull-request-page id token nil)
        (error
         (remhash id omnigent-session--pull-requests-pending))))))

(defun omnigent-sessions--refresh-turn-tree (id buffer)
  "Refresh linked PRs and descendants of ID for BUFFER."
  (puthash id (float-time) omnigent-session--resource-checked)
  (omnigent-session--refresh-pull-requests id)
  (omnigent-sessions--refresh-children
   id buffer
   (lambda (rows)
     (dolist (row rows)
       (omnigent-sessions--refresh-turn-tree
        (alist-get 'id row) buffer)))))

(defun omnigent-sessions-refresh-after-turn (id)
  "Refresh metadata, descendants, and linked PRs for session ID."
  (when-let* ((buffer (omnigent-sessions-buffer id)))
    (let ((row (omnigent-sessions-row id))
          (root-row
           (cl-find
            id
            omnigent-sessions
            :key (lambda (entry) (alist-get 'id entry))
            :test #'equal)))
      (condition-case err
          (omnigent-transport--request
           id "GET"
           (omnigent-transport--session-path
            id "?include_items=false")
           (lambda (status body)
             (when (and (eq buffer (omnigent-sessions-buffer id))
                        row (eq row (omnigent-sessions-row id))
                        (or (not root-row)
                            (memq root-row omnigent-sessions)))
               (cond
                ((not (omnigent-transport-success-p status))
                 (omnigent-sessions--error "Refresh session" status
                                           body))
                ((and (listp body) (equal id (alist-get 'id body)))
                 (let ((fields
                        (seq-filter
                         (lambda (field)
                           (assq (car field) row))
                         body)))
                   (if-let* ((parent
                              (alist-get 'parent_session_id row)))
                       (when fields
                         (omnigent-sessions--child-change
                          parent id fields))
                     (cl-flet
                      ((update
                        (rows)
                        (mapcar
                         (lambda (entry)
                           (if (equal id (alist-get 'id entry))
                               (omnigent-sessions--merge-child
                                entry fields)
                             entry))
                         rows)))
                      (setq omnigent-sessions
                            (update omnigent-sessions))
                      (maphash
                       (lambda (_ entry)
                         (when (listp (cadr entry))
                           (setf (cadr entry) (update (cadr entry)))))
                       omnigent-sessions--project-lists)))
                   (omnigent-session-render)))))))
        (error
         (omnigent-sessions--error "Refresh session" nil
                                   (error-message-string err)))))
    (omnigent-sessions--refresh-turn-tree id buffer)))

(defun omnigent-session--refresh-resources (&optional force)
  "Refresh resources for sessions in the open sidebar, immediately if FORCE."
  (if (not (get-buffer-window "*omnigent-sessions*" t))
      (omnigent-session--stop-resource-timer)
    (unless omnigent-session--resource-timer
      (setq omnigent-session--resource-timer
            (run-at-time
             omnigent-session--resource-refresh-interval
             omnigent-session--resource-refresh-interval
             #'omnigent-session--refresh-resources)))
    (let ((now (float-time)))
      (cl-labels
       ((visit
         (row)
         (let* ((id (alist-get 'id row))
                (checked
                 (gethash id omnigent-session--resource-checked 0)))
           (when (or force
                     (>= (- now checked)
                         omnigent-session--resource-refresh-interval))
             (puthash id now omnigent-session--resource-checked)
             (omnigent-session--refresh-pull-requests id))
           (mapc #'visit (omnigent-sessions-children id)))))
       (mapc #'visit (omnigent-sessions-visible))))))

(add-hook 'omnigent-sessions-change-hook #'omnigent-session-render)
(add-hook
 'omnigent-sessions-change-hook #'omnigent-session--refresh-resources)

(provide 'omnigent-sessions)
;;; omnigent-sessions.el ends here
