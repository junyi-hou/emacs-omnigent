;;; omnigent-integration-steps.el --- User actions for integration journeys -*- lexical-binding: t; -*-

;;; Commentary:

;; Steps that integration tests use to act as the user.  Each step goes
;; through the key binding, menu or prompt that the user sees, so a journey
;; test also covers that layer.  Use these steps instead of private
;; `omnigent--' functions.
;;
;; Prompts are answered with `omnigent-integration-answering'.  A prompt
;; with no matching answer fails the test at once, so a test cannot wait on
;; the minibuffer of a graphical frame.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'omnigent-integration-fixture)

(defvar omnigent-integration--answers nil
  "Answers for prompts as (MATCHER . ANSWER) pairs.
MATCHER is a regexp for the prompt, or :menu for a Transient menu.  ANSWER
is the reply, or a function called with the prompt and its choices.")

(defvar omnigent-integration--asked nil
  "Prompts asked while `omnigent-integration-answering' was active.")

(defun omnigent-integration--answer (prompt &optional choices)
  "Return the answer for PROMPT with CHOICES, or fail the test."
  (push prompt omnigent-integration--asked)
  (let ((entry
         (seq-find
          (lambda (entry)
            (and (stringp (car entry))
                 (stringp prompt)
                 (string-match-p (car entry) prompt)))
          omnigent-integration--answers)))
    (unless entry
      (ert-fail (list "Unexpected prompt" prompt)))
    (if (functionp (cdr entry))
        (funcall (cdr entry) prompt choices)
      (cdr entry))))

(defun omnigent-integration--menu-items (scope)
  "Return the (KEY LABEL COMMAND) suffixes in a row menu SCOPE."
  (if (and (consp scope) (listp (car scope)))
      (append (car scope) (and (listp (cdr scope)) (cdr scope)))
    scope))

(defun omnigent-integration--choose-menu (prefix _layout _edit &rest args)
  "Run the suffix of Transient PREFIX that the :menu answer names.
ARGS holds the menu :scope."
  (let* ((label (omnigent-integration--answer (format "Menu %s" prefix)))
         (items
          (omnigent-integration--menu-items (plist-get args :scope)))
         (item
          (seq-find
           (lambda (item) (equal label (nth 1 item))) items)))
    (unless item
      (ert-fail
       (list
        "Menu item not offered" label (mapcar #'cadr items))))
    (call-interactively (nth 2 item))))

(defmacro omnigent-integration-answering (answers &rest body)
  "Evaluate BODY and answer its prompts from ANSWERS.
ANSWERS is a list of (MATCHER . ANSWER) pairs.  MATCHER is a regexp that
matches the prompt text, or :menu to choose a Transient row menu item by
its label.  ANSWER is the reply, or a function called with the prompt and
its choices.  A prompt that no MATCHER matches fails the test."
  (declare (indent 1) (debug (form body)))
  `(let ((omnigent-integration--answers
          (mapcar
           (lambda (entry)
             (if (eq (car entry) :menu)
                 (cons "\\`Menu " (cdr entry))
               entry))
           ,answers)))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt choices &rest _)
                  (omnigent-integration--answer prompt choices)))
               ((symbol-function 'completing-read-multiple)
                (lambda (prompt choices &rest _)
                  (let ((answer
                         (omnigent-integration--answer prompt choices)))
                    (if (listp answer)
                        answer
                      (list answer)))))
               ((symbol-function 'read-string)
                (lambda (prompt &rest _)
                  (omnigent-integration--answer prompt)))
               ((symbol-function 'read-from-minibuffer)
                (lambda (prompt &rest _)
                  (omnigent-integration--answer prompt)))
               ((symbol-function 'read-passwd)
                (lambda (prompt &rest _)
                  (omnigent-integration--answer prompt)))
               ((symbol-function 'y-or-n-p)
                (lambda (prompt)
                  (omnigent-integration--answer prompt)))
               ((symbol-function 'yes-or-no-p)
                (lambda (prompt)
                  (omnigent-integration--answer prompt)))
               ((symbol-function 'transient-setup)
                #'omnigent-integration--choose-menu))
       ,@body)))

(defun omnigent-integration-press (keys)
  "Run the command bound to KEYS in the current buffer, as the user would.
KEYS is a string for `kbd'.  Fail the test if KEYS has no binding."
  (let ((command (key-binding (kbd keys))))
    (unless (commandp command)
      (ert-fail
       (list "No command bound to keys" keys (buffer-name))))
    (setq last-command-event (aref (kbd keys) 0))
    (call-interactively command)))

(defun omnigent-integration-goto-session-row (id)
  "Move point to the session list row for ID and return the list buffer."
  (let ((position
         (omnigent-integration--wait
          (lambda () (omnigent-integration--session-row id)))))
    (with-current-buffer "*omnigent-sessions*"
      (goto-char position)
      (when-let* ((window (get-buffer-window (current-buffer))))
        (set-window-point window position))
      (current-buffer))))

(defun omnigent-integration-goto-pr-row (id number)
  "Move point to pull request NUMBER under session ID in the session list.
Expand the session branch if needed.  Return the list buffer."
  (with-current-buffer (omnigent-integration-goto-session-row id)
    (unless (omnigent-integration--pull-request-row id number)
      (omnigent-integration-press "TAB"))
    (goto-char
     (omnigent-integration--wait
      (lambda ()
        (omnigent-session--refresh-resources t)
        (omnigent-integration--pull-request-row id number))
      65))
    (current-buffer)))

(defun omnigent-integration-row-action (id label &optional answers)
  "Choose LABEL from the row menu of session ID with the x key.
Answer later prompts from ANSWERS, as `omnigent-integration-answering' does."
  (with-current-buffer (omnigent-integration-goto-session-row id)
    (omnigent-integration-answering (cons (cons :menu label) answers)
      (omnigent-integration-press "x"))))

(defun omnigent-integration-pr-action (id number label &optional answers)
  "Choose LABEL from the menu of pull request NUMBER under session ID.
Answer later prompts from ANSWERS, as `omnigent-integration-answering' does."
  (with-current-buffer (omnigent-integration-goto-pr-row id number)
    (omnigent-integration-answering (cons (cons :menu label) answers)
      (omnigent-integration-press "x"))))

(defun omnigent-integration-open-pr-diff (id number)
  "Open the diff of pull request NUMBER under session ID and return it.
Wait until the diff buffer has a patch."
  (with-current-buffer (omnigent-integration-goto-pr-row id number)
    (omnigent-session-pull-request-diff))
  (let ((name
         (format "*omnigent-diff: %s:%s*"
                 id
                 (omnigent-integration--pr-url number))))
    (omnigent-integration--wait
     (lambda ()
       (when-let* ((buffer (get-buffer name)))
         (with-current-buffer buffer
           (and (> (buffer-size) 0) buffer)))))))

(defun omnigent-integration-compose (id text)
  "Open session ID and type TEXT at the end of its composer.
Return the conversation buffer."
  (let ((buffer (omnigent-conversation-open id)))
    (with-current-buffer buffer
      (omnigent-integration--wait #'omnigent-conversation-ready-p)
      (goto-char (point-max))
      (insert text))
    buffer))

(defun omnigent-integration-send (id text)
  "Type TEXT in the composer of session ID and send it with C-c C-c.
Return the conversation buffer."
  (with-current-buffer (omnigent-integration-compose id text)
    (omnigent-integration-press "C-c C-c")
    (current-buffer)))

(defun omnigent-integration-mock-reply (run match responses)
  "Make RUN's mock model answer prompts that contain MATCH with RESPONSES.
RESPONSES is a list of response alists for the mock's /mock/configure
route, such as ((text . \"Done\") (stream . t))."
  (omnigent-integration--post-json
   (concat (omnigent-integration-run-mock-url run) "/mock/configure")
   `((match . ,match) (responses . ,(vconcat responses)))))

(provide 'omnigent-integration-steps)

;;; omnigent-integration-steps.el ends here
