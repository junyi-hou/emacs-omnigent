;;; omnigent-workspace.el --- Workspace paths and patches -*- lexical-binding: t; -*-

;;; Commentary:
;; Map workspace paths, look up environment roots, and fetch workspace patches.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'omnigent-transport)

(defvar omnigent-workspace--host-records nil
  "Connection generation and host records from the latest host list.")

(defun omnigent-workspace--remember-hosts (generation hosts)
  "Store HOSTS if GENERATION is still the current connection."
  (when (= generation omnigent-transport--generation)
    (setq omnigent-workspace--host-records
          (cons generation (append hosts nil)))))

(defun omnigent-workspace-host-record (host-id)
  "Return the cached record for HOST-ID on the current connection."
  (when (eql
         (car omnigent-workspace--host-records)
         omnigent-transport--generation)
    (cl-find
     host-id
     (cdr omnigent-workspace--host-records)
     :key (lambda (row) (alist-get 'host_id row))
     :test #'equal)))

(defun omnigent-workspace-host-address (context)
  "Return the configured address for the session or host in CONTEXT.
CONTEXT is an alist with a host_id."
  (let* ((host-id (alist-get 'host_id context))
         (host (omnigent-workspace-host-record host-id)))
    (unless (stringp host-id)
      (error "Workspace host ID is unavailable"))
    (let ((address
           (funcall omnigent-host-address-function
                    (if host
                        (cons (cons 'host host) context)
                      context))))
      (unless (and (stringp address) (not (string-empty-p address)))
        (error "Invalid workspace host address"))
      (when (equal address "localhost")
        (setq address
              (url-host (url-generic-parse-url omnigent-server-url))))
      address)))

(defun omnigent-workspace-host-mapping (context)
  "Return the local marker or SSH prefix for host CONTEXT.
CONTEXT is a session or host alist with a host_id."
  (let ((address (omnigent-workspace-host-address context)))
    (if (member address '("localhost" "127.0.0.1" "::1" "[::1]"))
        'local
      (format "/ssh:%s:" address))))

(defun omnigent-workspace--path (session-id suffix)
  "Return the environment resource path for SESSION-ID and SUFFIX."
  (omnigent-transport--session-path
   session-id (concat "/resources/environments/default/" suffix)))

(defun omnigent-workspace-search (session-id query callback)
  "Search SESSION-ID for literal QUERY and pass status and body to CALLBACK."
  (omnigent-transport--request
   session-id "GET"
   (omnigent-workspace--path
    session-id
    (concat
     "content-search?q="
     (url-hexify-string query)
     "&case_sensitive=false&regex=false"))
   callback))

(defun omnigent-workspace--rpc-path (session-id method)
  "Return the relay URL path for SESSION-ID and workspace METHOD."
  (omnigent-transport--session-path
   session-id
   (concat
    "/workspace/omnigent.api.workspace.v1alpha1.WorkspaceService/"
    method)))

(defun omnigent-workspace-find-paths (id query callback)
  "Find files for QUERY in ID, preserving host order.
Use the directory prefix as the search root.  Pass CALLBACK the HTTP
status and workspace-relative paths, or the error response."
  (let ((directory (or (file-name-directory query) "")))
    (omnigent-workspace--check-path directory)
    (omnigent-transport--request
     id "POST" (omnigent-workspace--rpc-path id "SearchFiles")
     (lambda (status body)
       (if (not (omnigent-transport-success-p status))
           (funcall callback status body)
         (let ((rows (and (listp body) (alist-get 'results body))))
           (if (and (listp body)
                    (or (null rows) (vectorp rows))
                    (seq-every-p
                     (lambda (row)
                       (let ((path
                              (and (listp row)
                                   (alist-get
                                    'path (alist-get 'entry row)))))
                         (and (stringp path)
                              (not (string-empty-p path))
                              (not (file-name-absolute-p path))
                              (not
                               (member
                                ".." (split-string path "/"))))))
                     rows))
               (funcall callback
                        status
                        (mapcar
                         (lambda (row)
                           (concat
                            directory
                            (alist-get 'path (alist-get 'entry row))))
                         rows))
             (funcall callback nil "Invalid SearchFiles response")))))
     `((query . ,(substring query (length directory)))
       (mode . "FILE_SEARCH_MODE_FUZZY")
       (path . ,(directory-file-name directory))))))

(defun omnigent-workspace--filesystem-path (session-id path)
  "Return the REST filesystem URL path for SESSION-ID and relative PATH."
  (concat
   (omnigent-workspace--path session-id "filesystem")
   (unless (string-empty-p path)
     (concat
      "/"
      (mapconcat #'url-hexify-string (split-string path "/") "/")))))

(defun omnigent-workspace--check-path (path)
  "Check that PATH is relative to the workspace root."
  (unless (and (stringp path)
               (not (file-name-absolute-p path))
               (not (file-remote-p path))
               (not (member ".." (split-string path "/"))))
    (user-error "Expected a workspace-relative path")))

(defun omnigent-workspace--frame (payload)
  "Wrap the unibyte JSON PAYLOAD in a Connect message envelope."
  (let ((size (length payload)))
    (concat
     (unibyte-string
      0
      (logand (ash size -24) 255)
      (logand (ash size -16) 255)
      (logand (ash size -8) 255)
      (logand size 255))
     payload)))

(define-error
 'omnigent-workspace-stale
 "Workspace comparison changed since it was listed")

(defun omnigent-workspace--read-stream (body)
  "Return the file bytes in a complete Connect stream BODY."
  (let ((offset 0)
        (limit (length body))
        metadata
        ended
        chunks)
    (while (< offset limit)
      (when (or ended (> (+ offset 5) limit))
        (error "Invalid workspace file stream"))
      (let* ((flags (aref body offset))
             (size 0)
             (start (+ offset 5)))
        (dotimes (index 4)
          (setq size (+ (ash size 8) (aref body (+ offset 1 index)))))
        (setq offset (+ start size))
        (unless (and (memq flags '(0 2)) (<= offset limit))
          (error "Invalid workspace file envelope"))
        (let ((message
               (json-parse-string (decode-coding-string
                                   (substring body
                                              start offset)
                                   'utf-8)
                                  :object-type 'alist)))
          (cond
           ((= flags 2)
            (when-let* ((err (alist-get 'error message)))
              (signal
               (if (equal (alist-get 'code err) "failed_precondition")
                   'omnigent-workspace-stale
                 'error)
               (list
                (or (alist-get 'message err) (alist-get 'code err)))))
            (setq ended t))
           ((not metadata)
            (setq metadata (assq 'metadata message))
            (unless metadata
              (error "Missing workspace file metadata"))
            (when (eq (alist-get 'truncated (cdr metadata)) t)
              (error "Workspace file exceeds the server read limit")))
           (t
            (push (base64-decode-string
                   (or (alist-get 'data message) ""))
                  chunks))))))
    (let* ((bytes (apply #'concat (nreverse chunks)))
           (size (or (alist-get 'size (cdr metadata)) 0)))
      (unless (and ended
                   metadata
                   (= (length bytes)
                      (if (stringp size)
                          (string-to-number size)
                        size)))
        (error "Incomplete workspace file stream"))
      bytes)))

(defun omnigent-workspace--rest-file-bytes (body)
  "Return file bytes from the REST filesystem response BODY."
  (unless (and (listp body)
               (equal
                (alist-get 'object body)
                "session.environment.filesystem.file_content")
               (stringp (alist-get 'content body)))
    (error "Expected a workspace file"))
  (when (eq (alist-get 'truncated body) t)
    (error "Workspace file exceeds the server read limit"))
  (let ((content (alist-get 'content body)))
    (pcase (alist-get 'encoding body)
      ("utf-8" (encode-coding-string content 'utf-8-unix))
      ("base64" (base64-decode-string content))
      (_ (error "Unknown workspace file encoding")))))

(defun omnigent-workspace--check-host-path (path)
  "Check that PATH names a file by its absolute path on the host."
  (unless (and (stringp path)
               (string-prefix-p "/" path)
               (not (string-prefix-p "//" path))
               (not (file-remote-p path))
               (not (directory-name-p path))
               (not
                (seq-some
                 (lambda (part)
                   (member part '("" "." "..")))
                 (cdr (split-string path "/")))))
    (user-error "Expected an absolute host file path")))

(defun omnigent-workspace-read-family-file (session-id path callback)
  "Read absolute host PATH from a workspace in SESSION-ID's family.
The server picks the same-host family session whose workspace holds
PATH.  Call CALLBACK with (STATUS BYTES) on success or (STATUS ERROR)
on failure.  Reject a response the server does not mark as a family
read, so older servers cannot return an unrelated file."
  (omnigent-workspace--check-host-path path)
  (omnigent-transport--request
   session-id "GET"
   (concat
    (omnigent-workspace--filesystem-path
     session-id (substring path 1))
    "?scope=family&base=host")
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (funcall callback status body))
      ((not
        (equal
         (omnigent-transport-response-header
          "X-Omnigent-File-Scope")
         "family"))
       (funcall
        callback
        nil "Server cannot read files from other session workspaces"))
      (t
       (let ((result
              (condition-case err
                  (omnigent-workspace--rest-file-bytes body)
                (error
                 err))))
         (if (stringp result)
             (funcall callback status result)
           (funcall callback nil (error-message-string result)))))))))

(defun omnigent-workspace-etag (bytes)
  "Return the strong ETag that the server gives file BYTES."
  (format "\"%s\"" (secure-hash 'sha256 bytes)))

(defun omnigent-workspace-write-file
    (session-id path bytes etag callback)
  "Replace PATH in SESSION-ID with BYTES if its content matches ETAG.
PATH is relative to the workspace or absolute on the host.  Call
CALLBACK with (STATUS BODY).  The server answers 412 when the file no
longer matches ETAG.  The server stores only text, so BYTES that are
not UTF-8 fail with a nil STATUS."
  (if (file-name-absolute-p path)
      (omnigent-workspace--check-host-path path)
    (omnigent-workspace--check-path path)
    (when (or (string-empty-p path) (directory-name-p path))
      (user-error "Expected a workspace file")))
  (let ((text (decode-coding-string bytes 'utf-8-unix)))
    (if (seq-some
         (lambda (char) (eq (char-charset char) 'eight-bit)) text)
        (funcall callback nil "Only UTF-8 text files can be saved")
      (omnigent-transport--request
       session-id "PUT"
       (if (file-name-absolute-p path)
           (concat
            (omnigent-workspace--filesystem-path
             session-id (substring path 1))
            "?base=host")
         (omnigent-workspace--filesystem-path session-id path))
       callback
       (encode-coding-string
        (json-encode
         `((content . ,text) (encoding . "utf-8")))
        'utf-8)
       (omnigent-transport--merge-headers
        (omnigent-transport--request-headers session-id)
        `(("Content-Type" . "application/json")
          ("If-Match" . ,etag)))))))

(defun omnigent-workspace-read-file (session-id path callback)
  "Read relative PATH in SESSION-ID asynchronously.
Call CALLBACK with (STATUS BYTES) on success or (STATUS ERROR) on failure.
Use the session filesystem REST endpoint if the relay cannot read the file."
  (omnigent-workspace--check-path path)
  (when (or (string-empty-p path) (directory-name-p path))
    (user-error "Expected a workspace file"))
  (omnigent-transport--request
   session-id
   "POST"
   (omnigent-workspace--rpc-path session-id "ReadFile")
   (lambda (status body)
     (let ((bytes
            (when (and (omnigent-transport-success-p status)
                       (stringp body))
              (ignore-errors
                (omnigent-workspace--read-stream body)))))
       (if bytes
           (funcall callback status bytes)
         (omnigent-transport--request
          session-id
          "GET"
          (omnigent-workspace--filesystem-path session-id path)
          (lambda (rest-status rest-body)
            (if (not (omnigent-transport-success-p rest-status))
                (funcall callback rest-status rest-body)
              (let ((result
                     (condition-case err
                         (omnigent-workspace--rest-file-bytes
                          rest-body)
                       (error
                        err))))
                (if (stringp result)
                    (funcall callback rest-status result)
                  (funcall callback
                           nil
                           (error-message-string result))))))))))
   (omnigent-workspace--frame
    (encode-coding-string (json-encode `((path . ,path))) 'utf-8))
   (omnigent-transport--merge-headers
    (omnigent-transport--request-headers session-id)
    '(("Content-Type" . "application/connect+json")
      ("Connect-Protocol-Version" . "1")))))

(defun omnigent-workspace-list-directory
    (session-id directory callback)
  "List DIRECTORY in SESSION-ID asynchronously, following all pages.
An empty DIRECTORY selects the workspace root.  Call CALLBACK with
(STATUS ENTRIES) on success or (STATUS ERROR) on failure.  Each entry
has name, path and type fields in the REST filesystem format."
  (omnigent-workspace--check-path directory)
  (cl-labels
   ((page
     (relay cursor entries seen &optional relay-error)
     (omnigent-transport--request
      session-id
      (if relay
          "POST"
        "GET")
      (if relay
          (omnigent-workspace--rpc-path session-id "ListDirectory")
        (concat
         (omnigent-workspace--filesystem-path session-id directory)
         "?limit=1000&order=asc"
         (when cursor
           (concat "&after=" (url-hexify-string cursor)))))
      (lambda (status body)
        (let* ((rows
                (and (listp body)
                     (alist-get
                      (if relay
                          'entries
                        'data)
                      body)))
               (next
                (and (listp body)
                     (if relay
                         (alist-get 'nextPageToken body)
                       (when (eq (alist-get 'has_more body) t)
                         (or (alist-get 'last_id body) t)))))
               (valid
                (and (omnigent-transport-success-p status)
                     (if relay
                         (and (listp body)
                              (or (vectorp rows) (null rows)))
                       (vectorp rows))
                     (or (null next)
                         (equal next "")
                         (and (stringp next)
                              (not (member next seen)))))))
          (cond
           (valid
            (dolist (entry (append rows nil))
              (push (if relay
                        `((name . ,(alist-get 'name entry))
                          (path . ,(alist-get 'path entry))
                          (type
                           .
                           ,(if (equal
                                 (alist-get 'type entry)
                                 "ENTRY_TYPE_DIRECTORY")
                                "directory"
                              "file")))
                      entry)
                    entries))
            (if (and next (not (equal next "")))
                (page relay next entries (cons next seen) relay-error)
              (funcall callback status (nreverse entries))))
           (relay
            (page
             nil nil nil nil
             (unless (omnigent-transport-success-p status)
               (cons status body))))
           ((omnigent-transport-success-p status)
            (funcall callback
                     nil
                     "Invalid workspace directory listing"))
           (t
            (let ((first
                   (omnigent-transport-error-detail
                    (cdr relay-error)))
                  (last (omnigent-transport-error-detail body)))
              (when (and first
                         (not (equal first ""))
                         (not (equal first last)))
                (setq body
                      (concat
                       (unless (or (null last) (equal last ""))
                         (concat last "; "))
                       (omnigent-transport-error-message
                        "Connect" (car relay-error) first))))
              (funcall callback status body))))))
      (when relay
        `((path . ,directory)
          (pageSize . 1000)
          (pageToken . ,(or cursor "")))))))
   (page t nil nil nil)))

(defun omnigent-workspace-local-filename (root path &optional mapping)
  "Return a filename for ROOT and relative PATH using trusted MAPPING.
MAPPING must be `local' for a known local runner, or a TRAMP prefix string
for a remote runner.  Signal an error when direct access is unavailable."
  (unless (and (stringp root)
               (file-name-absolute-p root)
               (not (file-remote-p root))
               (stringp path)
               (not (file-name-absolute-p path))
               (not (member ".." (split-string path "/"))))
    (error "Invalid workspace root or relative path"))
  (unless (or (eq mapping 'local)
              (and (stringp mapping)
                   (file-remote-p (concat mapping "/"))))
    (error "Direct workspace access is unavailable"))
  (concat
   (if (eq mapping 'local)
       ""
     mapping)
   (expand-file-name path (file-name-as-directory root))))

(defun omnigent-workspace--changes (session-id callback)
  "Request changed paths for SESSION-ID and call CALLBACK with the response."
  (omnigent-transport--request
   session-id
   "GET"
   (omnigent-workspace--path session-id "changes")
   callback))

(defun omnigent-workspace--paths (body)
  "Extract workspace-relative paths from changes response BODY."
  (let ((data (alist-get 'data body)))
    (unless (and (vectorp data)
                 (cl-every
                  (lambda (entry)
                    (stringp (alist-get 'path entry)))
                  data))
      (error "Invalid workspace changes response"))
    (mapcar
     (lambda (entry) (alist-get 'path entry)) (append data nil))))

(defun omnigent-workspace--diff (path before after)
  "Generate a unified diff for PATH from BEFORE and AFTER text."
  (let ((default-directory temporary-file-directory)
        (old (make-temp-file "omnigent-before-"))
        (new nil))
    (unwind-protect
        (progn
          (setq new (make-temp-file "omnigent-after-"))
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file old
              (insert (or before "")))
            (with-temp-file new
              (insert (or after ""))))
          (with-temp-buffer
            (let ((status
                   (call-process "diff"
                                 nil
                                 t
                                 nil
                                 "-u"
                                 "-L"
                                 (concat "a/" path)
                                 "-L"
                                 (concat "b/" path)
                                 old
                                 new)))
              (unless (memq status '(0 1))
                (error "diff failed: %s" (buffer-string)))
              (buffer-string))))
      (delete-file old)
      (when new
        (delete-file new)))))

(defun omnigent-workspace--file-diff (session-id path callback)
  "Fetch a unified diff for PATH in SESSION-ID and call CALLBACK.
CALLBACK receives (STATUS DIFF) on success, or (STATUS ERROR) on failure."
  (omnigent-transport--request
   session-id "GET"
   (omnigent-workspace--path
    session-id
    (concat
     "diff/"
     (mapconcat #'url-hexify-string (split-string path "/") "/")))
   (lambda (status body)
     (if (not (omnigent-transport-success-p status))
         (funcall callback status body)
       (let ((result
              (condition-case err
                  (let ((before (alist-get 'before body))
                        (after (alist-get 'after body)))
                    (unless (and (listp body)
                                 (assq 'before body)
                                 (assq 'after body)
                                 (or (null before) (stringp before))
                                 (or (null after) (stringp after)))
                      (error "Invalid diff response for %s" path))
                    (omnigent-workspace--diff path before after))
                (error
                 err))))
         (if (stringp result)
             (funcall callback status result)
           (funcall callback nil (error-message-string result))))))))

(defun omnigent-workspace--repository-p (path)
  "Return non-nil for a safe workspace-relative repository PATH."
  (and (stringp path)
       (not (file-name-absolute-p path))
       (not (string-match-p "[[:cntrl:]]" path))
       (not
        (seq-intersection
         (split-string path "/") '("" "." ".." ".git")
         #'equal))))

(defun omnigent-workspace--worktree-file
    (id repository base file callback)
  "Compare FILE in REPOSITORY with BASE for session ID and call CALLBACK."
  (let* ((relative (alist-get 'path file))
         (path (concat repository "/" relative))
         (object (alist-get 'baseObject file)))
    (omnigent-workspace--check-path relative)
    (cl-labels
     ((after
       (before) "Read the working file and compare it with BEFORE."
       (if (equal (alist-get 'status file) "CHANGE_STATUS_DELETED")
           (finish before nil)
         (omnigent-workspace-read-file
          id path
          (lambda (status bytes)
            (if (omnigent-transport-success-p status)
                (finish before (decode-coding-string bytes 'utf-8))
              (funcall callback status bytes))))))
      (finish
       (before current) "Return the patch from BEFORE to CURRENT."
       (condition-case err
           (funcall callback
                    200
                    (omnigent-workspace--diff path before current))
         (error
          (funcall callback nil (error-message-string err))))))
     (cond
      ((omnigent-workspace--omitted-p file)
       (funcall callback 200 (format "# Omitted file: %s\n" path)))
      ((not object)
       (after nil))
      (t
       (omnigent-transport--request
        id "POST" (omnigent-workspace--rpc-path id "ReadBaseFile")
        (lambda (status body)
          (if (not (omnigent-transport-success-p status))
              (funcall callback status body)
            (condition-case err
                (after
                 (decode-coding-string
                  (omnigent-workspace--read-stream body) 'utf-8))
              (error
               (funcall callback nil (error-message-string err))))))
        (omnigent-workspace--frame
         (encode-coding-string
          (json-encode
           `((repository . ,repository)
             (path . ,relative)
             (commit . ,base)
             (object . ,object)))
          'utf-8))
        (omnigent-transport--merge-headers
         (omnigent-transport--request-headers id)
         '(("Content-Type" . "application/connect+json")
           ("Connect-Protocol-Version" . "1")))))))))

(defun omnigent-workspace--review-paths (body)
  "Choose which repository's changed paths to review from BODY."
  (let* ((paths (omnigent-workspace--paths body))
         (entries (append (alist-get 'data body) nil))
         (roots
          (delete-dups
           (seq-filter
            #'omnigent-workspace--repository-p
            (mapcar
             (lambda (entry)
               (alist-get 'repository_root entry))
             entries)))))
    (if (null roots)
        paths
      (let* ((choices
              (if (seq-every-p
                   (lambda (entry)
                     (member
                      (alist-get 'repository_root entry) roots))
                   entries)
                  roots
                (cons "." roots)))
             (choice
              (completing-read "Repository: " choices
                               nil
                               t
                               nil
                               nil
                               (car choices))))
        (mapcar
         (lambda (entry) (alist-get 'path entry))
         (seq-filter
          (lambda (entry)
            (let ((root (alist-get 'repository_root entry)))
              (if (equal choice ".")
                  (not (member root roots))
                (equal root choice))))
          entries))))))

(defconst omnigent-workspace--snapshot-feature
  "comparison.working_copy_snapshot"
  "Capability a host lists when it serves working-copy snapshots.")

(defconst omnigent-workspace--snapshot-attempts 3
  "Times to list a snapshot comparison before reporting it changed.")

(defun omnigent-workspace--connect-stream (id method payload callback)
  "Send PAYLOAD to the streaming workspace METHOD of session ID.
Call CALLBACK with the response STATUS and BODY."
  (omnigent-transport--request
   id "POST" (omnigent-workspace--rpc-path id method) callback
   (omnigent-workspace--frame
    (encode-coding-string (json-encode payload) 'utf-8))
   (omnigent-transport--merge-headers
    (omnigent-transport--request-headers id)
    '(("Content-Type" . "application/connect+json")
      ("Connect-Protocol-Version" . "1")))))

(defun omnigent-workspace--read-blob
    (id repository commit path object callback)
  "Read OBJECT at PATH in COMMIT of REPOSITORY for session ID.
Call CALLBACK with (STATUS TEXT) on success or (STATUS ERROR) on
failure.  A snapshot the host no longer keeps calls CALLBACK with
STATUS `stale'."
  (omnigent-workspace--connect-stream
   id "ReadBaseFile"
   `(,@
     (when repository
       `((repository . ,repository)))
     (path . ,path) (commit . ,commit) (object . ,object))
   (lambda (status body)
     (if (not (omnigent-transport-success-p status))
         (funcall callback status body)
       (condition-case err
           (funcall callback
                    status
                    (decode-coding-string
                     (omnigent-workspace--read-stream body) 'utf-8))
         (omnigent-workspace-stale
          (funcall callback 'stale (error-message-string err)))
         (error
          (funcall callback nil (error-message-string err))))))))

(defun omnigent-workspace--omitted-p (file)
  "Return non-nil when changed FILE has no text patch to show."
  (or (eq (alist-get 'binary file) t)
      (alist-get 'problem file)
      (seq-some
       (lambda (key)
         (member
          (alist-get key file)
          '("GIT_ENTRY_KIND_SYMLINK" "GIT_ENTRY_KIND_SUBMODULE")))
       '(workingKind baseKind))))

(defun omnigent-workspace--snapshot-file
    (id repository base snapshot file callback)
  "Compare FILE at BASE with its blob in SNAPSHOT for session ID.
REPOSITORY names the nested repository, or nil for the workspace."
  (let* ((relative (alist-get 'path file))
         (path
          (if repository
              (concat repository "/" relative)
            relative))
         (object (alist-get 'baseObject file))
         (head
          (and (not
                (equal
                 (alist-get 'status file) "CHANGE_STATUS_DELETED"))
               (alist-get 'object (alist-get 'committed file)))))
    (omnigent-workspace--check-path relative)
    (cl-labels
     ((side
       (commit blob next)
       "Read BLOB at COMMIT, or nothing without one, then call NEXT."
       (if (not blob)
           (funcall next nil)
         (omnigent-workspace--read-blob
          id repository commit relative blob
          (lambda (status text)
            (if (omnigent-transport-success-p status)
                (funcall next text)
              (funcall callback status text)))))))
     (cond
      ((omnigent-workspace--omitted-p file)
       (funcall callback 200 (format "# Omitted file: %s\n" path)))
      ((and (not head)
            (not
             (equal
              (alist-get 'status file) "CHANGE_STATUS_DELETED")))
       (funcall callback
                nil
                (format "Missing snapshot blob for %s" path)))
      (t
       (side
        base object
        (lambda (before)
          (side
           snapshot head
           (lambda (after)
             (condition-case err
                 (funcall callback
                          200
                          (omnigent-workspace--diff
                           path before after))
               (error
                (funcall callback
                         nil
                         (error-message-string err)))))))))))))

(defun omnigent-workspace--snapshot-finished (base)
  "Return the finished snapshot in comparison BASE, or nil while pending."
  (let* ((snapshot (alist-get 'snapshot base))
         (captured (alist-get 'capturedAtUnix snapshot)))
    (and snapshot
         (cond
          ((stringp captured)
           (not (member captured '("" "0"))))
          ((numberp captured)
           (> captured 0)))
         snapshot)))

(defun omnigent-workspace-snapshots-p (session-id callback)
  "Call CALLBACK with non-nil if SESSION-ID's host serves snapshots."
  (let ((generation omnigent-transport--generation))
    (omnigent-transport--request
     session-id
     "POST"
     (omnigent-workspace--rpc-path session-id "GetCapabilities")
     (lambda (status body)
       (when (= generation omnigent-transport--generation)
         (funcall callback
                  (and (omnigent-transport-success-p status)
                       (listp body)
                       (seq-contains-p
                        (alist-get 'capabilities body)
                        omnigent-workspace--snapshot-feature)))))
     (make-hash-table :test 'equal))))

(defun omnigent-workspace--snapshot-diff
    (session-id repository callback fallback &optional base)
  "Fetch SESSION-ID's working-copy diff from the host's snapshot.
REPOSITORY names a nested repository, or nil for the workspace.  BASE
names a revision to compare the snapshot with; nil compares it with
HEAD.  Call CALLBACK with (STATUS DIFF) or (STATUS ERROR).  Call
FALLBACK with no arguments when the host has no snapshot to serve."
  (let ((generation omnigent-transport--generation))
    (cl-labels
     ((current-p
       ()
       "Return non-nil if the server connection is unchanged."
       (= generation omnigent-transport--generation))
      (listing
       (attempt) "List the snapshot comparison for ATTEMPT."
       (omnigent-transport--request
        session-id "POST"
        (omnigent-workspace--rpc-path
         session-id "ListWorkingCopyChanges")
        (lambda (status body)
          (when (current-p)
            (let* ((base (and (listp body) (alist-get 'base body)))
                   (snapshot
                    (omnigent-workspace--snapshot-finished base)))
              (if (or (not (omnigent-transport-success-p status))
                      (alist-get 'unavailable base)
                      (not snapshot))
                  (funcall fallback)
                (files
                 attempt
                 (append (alist-get 'files body) nil)
                 (alist-get 'base base)
                 snapshot
                 nil)))))
        `(,@
          (when repository
            `((repository . ,repository)))
          (comparison
           .
           ,(if base
                `((kind . "COMPARISON_KIND_REVISIONS")
                  (baseRevision . ,base)
                  (headRevision . ""))
              '((kind . "COMPARISON_KIND_LAST_COMMIT"))))
          (fromSnapshot . t)
          (nestedRepositories
           . "NESTED_REPOSITORY_HANDLING_AS_MULTIPLE_REPOSITORIES"))))
      (files
       (attempt pending base snapshot patches)
       "Append patches for PENDING files and finish with PATCHES."
       (when (current-p)
         (if (null pending)
             (let ((skipped (alist-get 'skippedFiles snapshot)))
               (funcall
                callback
                200
                (concat
                 (apply #'concat (nreverse patches))
                 (when (and (numberp skipped) (> skipped 0))
                   (format
                    "# Omitted %d files the snapshot left out\n"
                    skipped)))))
           (omnigent-workspace--snapshot-file
            session-id
            repository
            base
            (alist-get 'commit snapshot)
            (car pending)
            (lambda (status result)
              (cond
               ((omnigent-transport-success-p status)
                (files
                 attempt
                 (cdr pending)
                 base
                 snapshot
                 (cons result patches)))
               ((and (eq status 'stale)
                     (< attempt
                        omnigent-workspace--snapshot-attempts))
                (listing (1+ attempt)))
               ((eq status 'stale)
                (funcall callback nil result))
               (t
                (funcall callback status result)))))))))
     (omnigent-workspace-snapshots-p
      session-id
      (lambda (served)
        (if served
            (listing 1)
          (funcall fallback)))))))

(defun omnigent-workspace-snapshot-patch
    (session-id base callback &optional repository)
  "Fetch the patch from BASE to the working-copy snapshot of SESSION-ID.
BASE is a revision, or nil for HEAD.  REPOSITORY names a nested
repository.  Call CALLBACK with (STATUS PATCH) or (STATUS ERROR)."
  (omnigent-workspace--snapshot-diff
   session-id repository callback
   (lambda ()
     (funcall callback nil "The working-copy snapshot is not ready"))
   base))

(defun omnigent-workspace--fetch-diff
    (session-id callback &optional repository)
  "Fetch a unified diff for SESSION-ID in REPOSITORY and call CALLBACK.
CALLBACK receives (STATUS DIFF) on success, or (STATUS ERROR) on failure.
Read the diff from the host's working-copy snapshot when it serves one,
so every file comes from the same moment.  Otherwise read each file
live, which gives a best-effort view."
  (omnigent-workspace--snapshot-diff
   session-id repository callback
   (lambda ()
     (omnigent-workspace--fetch-live-diff session-id callback
                                          repository))))

(defun omnigent-workspace--fetch-live-diff
    (session-id callback &optional repository)
  "Fetch a unified diff for SESSION-ID in REPOSITORY from live files.
CALLBACK receives (STATUS DIFF) on success, or (STATUS ERROR) on failure.
The result is a best-effort view, not an atomic snapshot."
  (let ((generation omnigent-transport--generation)
        patches)
    (cl-labels
     ((next
       (files base)
       "Append patches for FILES against BASE in listing order."
       (when (= generation omnigent-transport--generation)
         (if (null files)
             (funcall callback
                      200
                      (apply #'concat (nreverse patches)))
           (let ((done
                  (lambda (status result)
                    (if (not (omnigent-transport-success-p status))
                        (funcall callback status result)
                      (push result patches)
                      (next (cdr files) base)))))
             (if repository
                 (omnigent-workspace--worktree-file
                  session-id repository base (car files) done)
               (omnigent-workspace--file-diff
                session-id (car files) done)))))))
     (if repository
         (omnigent-transport--request
          session-id "POST"
          (omnigent-workspace--rpc-path
           session-id "ListWorkingCopyChanges")
          (lambda (status body)
            (if (not (omnigent-transport-success-p status))
                (funcall callback status body)
              (let* ((base (alist-get 'base body))
                     (problem
                      (omnigent-workspace--unavailable-message base)))
                (if problem
                    (funcall callback nil problem)
                  (next
                   (append (alist-get 'files body) nil)
                   (alist-get 'base base))))))
          `((repository . ,repository)
            (comparison . ((kind . "COMPARISON_KIND_LAST_COMMIT")))))
       (omnigent-workspace--changes
        session-id
        (lambda (status body)
          (when (= generation omnigent-transport--generation)
            (if (not (omnigent-transport-success-p status))
                (funcall callback status body)
              (condition-case err
                  (next (omnigent-workspace--review-paths body) nil)
                (quit
                 nil)
                (error
                 (funcall callback
                          nil
                          (error-message-string err))))))))))))

(defconst omnigent-workspace--empty-trees
  '("4b825dc642cb6eb9a060e54bf8d69288fbee4904"
    "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321")
  "Git empty tree names for SHA-1 and SHA-256 repositories.")

(defun omnigent-workspace--stream-messages (body)
  "Return the JSON messages in a complete Connect stream BODY.
Signal an error for a malformed stream or an error in its end frame."
  (let ((offset 0)
        (limit (length body))
        ended
        messages)
    (while (< offset limit)
      (when (or ended (> (+ offset 5) limit))
        (error "Invalid workspace stream"))
      (let* ((flags (aref body offset))
             (size 0)
             (start (+ offset 5)))
        (dotimes (index 4)
          (setq size (+ (ash size 8) (aref body (+ offset 1 index)))))
        (setq offset (+ start size))
        (unless (and (memq flags '(0 2)) (<= offset limit))
          (error "Invalid workspace stream envelope"))
        (let ((message
               (json-parse-string (decode-coding-string
                                   (substring body
                                              start offset)
                                   'utf-8)
                                  :object-type 'alist)))
          (if (/= flags 2)
              (push message messages)
            (when-let* ((err (alist-get 'error message)))
              (error "%s" (omnigent-transport-error-detail err)))
            (setq ended t)))))
    (unless ended
      (error "Incomplete workspace stream"))
    (nreverse messages)))

(defun omnigent-workspace--unavailable-message (base)
  "Describe why the comparison BASE is unavailable, or return nil."
  (when-let* ((unavailable (alist-get 'unavailable base)))
    (format "Comparison unavailable: %s"
            (or (alist-get 'problem unavailable) "unknown problem"))))

(defun omnigent-workspace-branch-commits
    (session-id callback &optional repository working-copy)
  "List SESSION-ID's commits beyond the default branch in REPOSITORY.
Call CALLBACK with (STATUS COMMITS) on success or (STATUS ERROR) on
failure.  COMMITS is a list of alists, newest first.  With WORKING-COPY,
ask for the host's working-copy snapshot and list a finished one with
uncommitted changes first, as an alist with a non-nil `workingCopy'."
  (omnigent-transport--request
   session-id
   "POST"
   (omnigent-workspace--rpc-path session-id "ListBranchCommits")
   (lambda (status body)
     (cond
      ((not (omnigent-transport-success-p status))
       (funcall callback status body))
      ((not (listp body))
       (funcall callback nil "Invalid ListBranchCommits response"))
      ((omnigent-workspace--unavailable-message
        (alist-get 'base body))
       (funcall callback
                nil
                (omnigent-workspace--unavailable-message
                 (alist-get 'base body))))
      (t
       (let* ((commits (alist-get 'commits body))
              (snapshot
               (omnigent-workspace--snapshot-finished
                `((snapshot . ,(alist-get 'workingCopy body)))))
              (commit (alist-get 'commit snapshot)))
         (if (or (null commits) (vectorp commits))
             (funcall callback
                      status
                      (append
                       (when (and (stringp commit)
                                  (not (string-empty-p commit)))
                         `(((object . ,commit)
                            (subject . "Uncommitted changes")
                            (workingCopy . t))))
                       commits nil))
           (funcall callback
                    nil
                    "Invalid ListBranchCommits response"))))))
   (if (or repository working-copy)
       `(,@
         (when repository
           `((repository . ,repository)))
         ,@
         (when working-copy
           '((includeWorkingCopy . t))))
     (make-hash-table :test 'equal))))

(defun omnigent-workspace-commit-base
    (session-id commit callback &optional repository)
  "Resolve the parent of COMMIT in SESSION-ID and REPOSITORY.
COMMIT is an alist from `omnigent-workspace-branch-commits'.  Call
CALLBACK with (STATUS BASE) on success or (STATUS ERROR) on failure.
A root commit uses the empty tree as its base."
  (let ((object (alist-get 'object commit)))
    (if (eq (alist-get 'root commit) t)
        (funcall callback
                 200
                 (seq-find
                  (lambda (tree)
                    (= (length tree) (length object)))
                  omnigent-workspace--empty-trees))
      (omnigent-transport--request
       session-id "POST"
       (omnigent-workspace--rpc-path
        session-id "ResolveWorkingCopyBase")
       (lambda (status body)
         (let* ((base (and (listp body) (alist-get 'base body)))
                (parent (alist-get 'mergeBase base)))
           (cond
            ((not (omnigent-transport-success-p status))
             (funcall callback status body))
            ((omnigent-workspace--unavailable-message base)
             (funcall callback
                      nil
                      (omnigent-workspace--unavailable-message base)))
            ((and (stringp parent) (not (string-empty-p parent)))
             (funcall callback status parent))
            (t
             (funcall callback
                      nil
                      "Invalid ResolveWorkingCopyBase response")))))
       `(,@
         (when repository
           `((repository . ,repository)))
         (comparison
          (kind . "COMPARISON_KIND_REVISIONS")
          (baseRevision . ,(concat object "^"))
          (headRevision . ,object)))))))

(defun omnigent-workspace-comparison-patch
    (session-id base head callback &optional repository)
  "Fetch all pages from BASE to HEAD in SESSION-ID and REPOSITORY.
BASE and HEAD are full commit names.  Call CALLBACK with (STATUS PATCH)
on success or (STATUS ERROR) on failure.  Files too large for the
server are listed in a trailing comment line."
  (cl-labels
   ((page
     (cursor patches skipped)
     (omnigent-transport--request
      session-id
      "POST"
      (omnigent-workspace--rpc-path session-id "ReadComparisonPatch")
      (lambda (status body)
        (let ((messages
               (and (omnigent-transport-success-p status)
                    (stringp body)
                    (condition-case err
                        (omnigent-workspace--stream-messages body)
                      (error
                       err))))
              next)
          (cond
           ((not (omnigent-transport-success-p status))
            (funcall callback status body))
           ((not (listp messages))
            (funcall callback
                     nil
                     "Invalid ReadComparisonPatch response"))
           ((eq (car messages) 'error)
            (funcall callback nil (error-message-string messages)))
           (t
            (dolist (message messages)
              (if-let* ((file (alist-get 'file message)))
                  (if (eq (alist-get 'tooLarge file) t)
                      (push (alist-get 'path file) skipped)
                    (push (decode-coding-string
                           (base64-decode-string
                            (or (alist-get 'patch file) ""))
                           'utf-8)
                          patches))
                (when-let* ((page (assq 'page message)))
                  (setq next
                        (alist-get 'nextStartAfter (cdr page))))))
            (if (and (stringp next) (not (string-empty-p next)))
                (if (equal next cursor)
                    (funcall callback
                             nil
                             "Repeated ReadComparisonPatch page")
                  (page next patches skipped))
              (funcall callback
                       status
                       (concat
                        (apply #'concat (reverse patches))
                        (when skipped
                          (format "# Omitted large files: %s\n"
                                  (string-join (reverse skipped)
                                               ", "))))))))))
      (omnigent-workspace--frame
       (encode-coding-string
        (json-encode
         `(,@
           (when repository
             `((repository . ,repository)))
           (base . ,base) (head . ,head) ,@
           (when cursor
             `((startAfter . ,cursor)))))
        'utf-8))
      (omnigent-transport--merge-headers
       (omnigent-transport--request-headers session-id)
       '(("Content-Type" . "application/connect+json")
         ("Connect-Protocol-Version" . "1"))))))
   (page nil nil nil)))

(provide 'omnigent-workspace)
;;; omnigent-workspace.el ends here
