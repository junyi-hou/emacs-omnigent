;;; omnigent-integration-memory-test.el --- Personal memory journeys -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-memory-request
    (method path &optional data)
  "Send METHOD with DATA to the memory entry at PATH.
A PUT names its path in DATA.  Return (STATUS . BODY) so a missing entry
can be checked."
  (let (result)
    (omnigent-transport-request
     method
     (if data
         "/v1/memory/entry"
       (omnigent-memory--entry-url path))
     (lambda (status body) (setq result (cons status body))) data)
    (ert-info
     ((format "%s memory %s answers" method path))
     (omnigent-integration--wait (lambda () result)))
    result))

(defun omnigent-integration-memory-entry (path)
  "Return the server entry at PATH, or nil when it is missing."
  (let ((result (omnigent-integration-memory-request "GET" path)))
    (unless (eq 404 (car result))
      (ert-info
       ((format "GET memory %s succeeds" path))
       (should (omnigent-transport-success-p (car result))))
      (cdr result))))

(defun omnigent-integration-memory-ready (buffer)
  "Wait for memory requests in BUFFER and select it."
  (ert-info
   ("The memory request completes")
   (omnigent-integration--wait
    (lambda ()
      (not (buffer-local-value 'omnigent-memory--busy buffer)))))
  (switch-to-buffer buffer))

(defun omnigent-integration-memory-goto (path)
  "Move point to the list row for PATH."
  (goto-char (point-min))
  (while (and (not (eobp)) (not (equal (tabulated-list-get-id) path)))
    (forward-line))
  (ert-info
   ((format "The list shows %s" path))
   (should (equal (tabulated-list-get-id) path))))

(defun omnigent-integration-memory-open (path)
  "Open the note at PATH from the list with RET and select its buffer."
  (omnigent-integration-memory-goto path)
  (omnigent-integration-press "RET")
  (let ((name (format "*Memory %s*" path)))
    (ert-info
     ((format "RET opens the details buffer for %s" path))
     (omnigent-integration--wait (lambda () (get-buffer name))))
    (switch-to-buffer name)))

(defun omnigent-integration-memory-save (list-buffer)
  "Save the details buffer and wait for LIST-BUFFER to reload."
  (let ((draft (current-buffer)))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Saving closes the details buffer")
     (omnigent-integration--wait
      (lambda () (not (buffer-live-p draft))))))
  (omnigent-integration-memory-ready list-buffer))

(defun omnigent-integration-memory-summary ()
  "Return the settings summary shown above the note content."
  (overlay-get omnigent-memory--summary 'before-string))

(defmacro omnigent-integration-memory-with-list (paths &rest body)
  "Run BODY in the memory list and delete PATHS afterwards.
Bind `list-buffer' to the list.  Each element of PATHS is a path or a
\(PATH DESCRIPTION CONTENT) list to save before opening the list."
  (declare (indent 1))
  `(let ((omnigent-integration--server-environment
          '("OMNIGENT_FEATURES=memory")))
     (omnigent-integration-with-run
      run
      (let ((omnigent-server-url
             (omnigent-integration-run-server-url run))
            (omnigent-auth-token-function nil)
            (paths ,paths))
        (save-window-excursion
          (unwind-protect
              (progn
                (dolist (entry paths)
                  (when (consp entry)
                    (omnigent-integration-memory-request
                     "PUT" (nth 0 entry)
                     `((path . ,(nth 0 entry))
                       (description . ,(nth 1 entry))
                       (content . ,(nth 2 entry))))))
                (omnigent-integration-run-command #'omnigent-memory)
                (let ((list-buffer (current-buffer)))
                  (omnigent-integration-memory-ready list-buffer)
                  ,@body))
            (dolist (entry paths)
              (omnigent-integration-memory-request
               "DELETE"
               (if (consp entry)
                   (car entry)
                 entry)))))))))

(ert-deftest omnigent-integration-memory-create ()
  "Create a note, read the header, set its path and description, and save."
  (omnigent-integration-memory-with-list '("/user/created")
    (omnigent-integration-answering
     '((omnigent-memory-menu "c")) (omnigent-integration-press "?"))
    (ert-info
     ("Create opens an empty details buffer")
     (should (derived-mode-p 'omnigent-memory-detail-mode))
     (should (zerop (buffer-size)))
     (should
      (equal
       "  C-c C-c Save  C-c C-k Cancel  C-c C-o Settings"
       (format-mode-line header-line-format))))
    (insert "Run tests")
    (omnigent-integration-answering
     '((omnigent-memory-settings "p" "d")
       ("Memory path" . "/user/created") ("Description" . "Tests"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("The summary shows the settings above the content")
     (should
      (string-search
       "/user/created" (omnigent-integration-memory-summary)))
     (should
      (string-search "Tests" (omnigent-integration-memory-summary)))
     (should (equal "Run tests" (buffer-string))))
    (ert-info
     ("Settings stay local until the note is saved")
     (should-not (omnigent-integration-memory-entry "/user/created")))
    (omnigent-integration-memory-save list-buffer)
    (ert-info
     ("Saving writes the note and lists it")
     (omnigent-integration-memory-goto "/user/created")
     (let ((entry
            (omnigent-integration-memory-entry "/user/created")))
       (should (equal "Run tests" (alist-get 'content entry)))
       (should (equal "Tests" (alist-get 'description entry)))))))

(ert-deftest omnigent-integration-memory-create-path-prompt ()
  "Save a new note without a path and answer the path prompt."
  (omnigent-integration-memory-with-list '("/user/prompted")
    (omnigent-integration-answering
     '((omnigent-memory-menu "c")) (omnigent-integration-press "?"))
    (insert "Prompted")
    (omnigent-integration-answering
     '(("Memory path" . "/user/prompted"))
     (omnigent-integration-memory-save list-buffer))
    (ert-info
     ("The note is saved at the answered path")
     (should
      (equal
       "Prompted"
       (alist-get
        'content
        (omnigent-integration-memory-entry "/user/prompted")))))))

(ert-deftest omnigent-integration-memory-edit ()
  "Open a note with RET, edit its content and description in place, and save."
  (omnigent-integration-memory-with-list '(("/user/edited"
                                            "Tests"
                                            "Run tests"))
    (omnigent-integration-memory-open "/user/edited")
    (ert-info
     ("RET opens the note in an editable details buffer")
     (should (derived-mode-p 'omnigent-memory-detail-mode))
     (should-not buffer-read-only)
     (should (equal "Run tests" (buffer-string)))
     (should
      (string-search
       "/user/edited" (omnigent-integration-memory-summary))))
    (goto-char (point-max))
    (insert " first")
    (omnigent-integration-answering
     '((omnigent-memory-settings "d") ("Description" . "Priority"))
     (omnigent-integration-press "C-c C-o"))
    (omnigent-integration-memory-save list-buffer)
    (ert-info
     ("Saving writes the content and description together")
     (let ((entry (omnigent-integration-memory-entry "/user/edited")))
       (should (equal "Run tests first" (alist-get 'content entry)))
       (should (equal "Priority" (alist-get 'description entry)))))))

(ert-deftest omnigent-integration-memory-move ()
  "Change a note's path, decline the move, then confirm it."
  (omnigent-integration-memory-with-list '(("/user/old"
                                            "Tests"
                                            "Run tests")
                                           "/user/new")
    (omnigent-integration-memory-open "/user/old")
    (omnigent-integration-answering
     '((omnigent-memory-settings "p") ("Memory path" . "/user/new"))
     (omnigent-integration-press "C-c C-o"))
    (ert-info
     ("The summary warns that saving moves the note")
     (should
      (string-search
       "moves the note from /user/old"
       (omnigent-integration-memory-summary))))
    (let ((draft (current-buffer)))
      (omnigent-integration-answering
       '(("Move memory" . nil))
       (omnigent-integration-press "C-c C-c"))
      (ert-info
       ("Declining the move keeps the draft and the old note")
       (should (buffer-live-p draft))
       (should (omnigent-integration-memory-entry "/user/old"))
       (should-not (omnigent-integration-memory-entry "/user/new"))))
    (omnigent-integration-answering
     '(("Move memory" . t))
     (omnigent-integration-memory-save list-buffer))
    (ert-info
     ("Confirming writes the new path and deletes the old one")
     (should-not (omnigent-integration-memory-entry "/user/old"))
     (should
      (equal
       "Run tests"
       (alist-get
        'content (omnigent-integration-memory-entry "/user/new"))))
     (omnigent-integration-memory-goto "/user/new"))))

(ert-deftest omnigent-integration-memory-discard ()
  "Decline and then confirm discarding an edited note."
  (omnigent-integration-memory-with-list '(("/user/discarded"
                                            "Tests"
                                            "Run tests"))
    (omnigent-integration-memory-open "/user/discarded")
    (let ((draft (current-buffer)))
      (insert "Discard ")
      (omnigent-integration-answering
       '(("Discard memory" . nil))
       (omnigent-integration-press "C-c C-k"))
      (ert-info
       ("Declining keeps the draft intact")
       (should (equal "Discard Run tests" (buffer-string))))
      (omnigent-integration-answering
       '(("Discard memory" . t))
       (omnigent-integration-press "C-c C-k"))
      (ert-info
       ("Confirming closes the draft and leaves the note unchanged")
       (should-not (buffer-live-p draft))
       (should
        (equal
         "Run tests"
         (alist-get
          'content
          (omnigent-integration-memory-entry "/user/discarded"))))))))

(ert-deftest omnigent-integration-memory-description ()
  "Change a description from the list menu."
  (omnigent-integration-memory-with-list '(("/user/described"
                                            "Tests"
                                            "Run tests"))
    (omnigent-integration-memory-goto "/user/described")
    (omnigent-integration-answering
     '((omnigent-memory-menu "d")
       ("Description" . "Priority"))
     (omnigent-integration-press "?"))
    (omnigent-integration-memory-ready list-buffer)
    (ert-info
     ("The description changes and the content stays")
     (let ((entry
            (omnigent-integration-memory-entry "/user/described")))
       (should (equal "Priority" (alist-get 'description entry)))
       (should (equal "Run tests" (alist-get 'content entry)))))))

(ert-deftest omnigent-integration-memory-delete ()
  "Decline and then confirm deleting a note from the list menu."
  (omnigent-integration-memory-with-list '(("/user/deleted"
                                            "Tests"
                                            "Run tests"))
    (omnigent-integration-memory-goto "/user/deleted")
    (omnigent-integration-answering
     '((omnigent-memory-menu "k")
       ("Delete memory" . nil))
     (omnigent-integration-press "?"))
    (ert-info
     ("Declining keeps the note")
     (should (omnigent-integration-memory-entry "/user/deleted")))
    (omnigent-integration-answering
     '((omnigent-memory-menu "k")
       ("Delete memory" . t))
     (omnigent-integration-press "?"))
    (omnigent-integration-memory-ready list-buffer)
    (ert-info
     ("Confirming removes the note from the server and the list")
     (should-not (omnigent-integration-memory-entry "/user/deleted"))
     (should-not (assoc "/user/deleted" tabulated-list-entries)))))

(ert-deftest omnigent-integration-memory-toggle ()
  "Change agent access, reopen memory and restore the initial choice."
  (omnigent-integration-memory-with-list nil
    (let ((initial omnigent-memory--enabled))
      (ert-info ("Agent access starts on") (should initial))
      (dotimes (_ 2)
        (let ((before omnigent-memory--enabled))
          (omnigent-integration-answering
           '((omnigent-memory-menu "t"))
           (omnigent-integration-press "?"))
          (omnigent-integration-memory-ready (current-buffer))
          (ert-info
           ("Toggling changes the shown preference")
           (should-not (eq before omnigent-memory--enabled)))
          (kill-buffer)
          (omnigent-integration-run-command #'omnigent-memory)
          (omnigent-integration-memory-ready (current-buffer))
          (ert-info
           ("Reopening shows the saved preference")
           (should-not (eq before omnigent-memory--enabled))
           (should
            (eq
             (eq omnigent-memory--enabled t)
             (eq
              t
              (alist-get
               'enabled
               (omnigent-integration--get-json
                "/v1/settings/managed-memory"))))))))
      (ert-info
       ("Two toggles restore the initial choice")
       (should (eq initial omnigent-memory--enabled))))))
