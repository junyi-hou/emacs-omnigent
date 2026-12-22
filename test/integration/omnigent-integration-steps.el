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
(require 'transient)
(require 'omnigent-integration-fixture)

(defvar omnigent-integration--answers nil
  "Answers for prompts as (MATCHER . ANSWER) pairs.
MATCHER is a regexp for the prompt, :menu for a row menu, or the symbol of
a Transient prefix.  ANSWER is the reply, a function called with the prompt
and its choices, or for a prefix the keys to press in it, in order.")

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
      (ert-info
       ((format "The journey supplies an answer for prompt %S"
                prompt))
       (ert-fail (list "Unexpected prompt" prompt))))
    (if (functionp (cdr entry))
        (funcall (cdr entry) prompt choices)
      (cdr entry))))

(defun omnigent-integration--menu-items (scope)
  "Return the (KEY LABEL COMMAND) suffixes in a row menu SCOPE."
  (if (and (consp scope) (listp (car scope)))
      (append (car scope) (and (listp (cdr scope)) (cdr scope)))
    scope))

(defun omnigent-integration--suffix-plist (prefix key)
  "Return the property list of the suffix bound to KEY in PREFIX's layout."
  (let ((suffix
         (ignore-errors
           (transient-get-suffix prefix key))))
    (unless suffix
      (ert-info
       ((format "Menu %s binds key %s" prefix key))
       (ert-fail (list "Menu has no key" prefix key))))
    ;; Transient 0.7 uses (LEVEL CLASS PLIST); later versions inline
    ;; the plist after the class.
    (let ((parts (append suffix nil)))
      (or (seq-find
           (lambda (part)
             (and (consp part) (keywordp (car part))))
           parts)
          (seq-drop-while
           (lambda (part) (not (keywordp part))) parts)))))

(defun omnigent-integration--suffix-offered-p (plist)
  "Return non-nil if the suffix with PLIST is shown and can be used."
  (cl-flet
   ((holds
     (key)
     (when-let* ((test (plist-get plist key)))
       (funcall test))))
   (and (or (not (plist-member plist :if)) (holds :if))
        (not (holds :if-not)) (not (holds :inapt-if))
        (or (not (plist-member plist :inapt-if-not))
            (holds :inapt-if-not)))))

(defun omnigent-integration--press-menu-key (prefix)
  "Press the next key that the answers list for Transient PREFIX.
Do nothing when no key is left, as if the user left the menu open."
  (let ((entry (assq prefix omnigent-integration--answers)))
    (when (cdr entry)
      (let* ((key (pop (cdr entry)))
             (plist (omnigent-integration--suffix-plist prefix key)))
        (push (format "Menu %s key %s" prefix key)
              omnigent-integration--asked)
        (unless (omnigent-integration--suffix-offered-p plist)
          (ert-info
           ((format "Menu %s enables key %s" prefix key))
           (ert-fail
            (list "Menu key is hidden or inapt" prefix key))))
        (call-interactively (plist-get plist :command))))))

(defun omnigent-integration--choose-menu
    (prefix &optional _layout _edit &rest args)
  "Act in the Transient menu PREFIX as the answers say.
For a prefix with listed keys, press the next key.  Otherwise run the
suffix that the :menu answer names among the :scope items in ARGS."
  (if (assq prefix omnigent-integration--answers)
      (omnigent-integration--press-menu-key prefix)
    (let* ((label
            (omnigent-integration--answer (format "Menu %s" prefix)))
           (items
            (omnigent-integration--menu-items
             (plist-get args :scope)))
           (item
            (seq-find
             (lambda (item) (equal label (nth 1 item))) items)))
      (unless item
        (ert-info
         ((format "The menu offers action %S" label))
         (ert-fail
          (list
           "Menu item not offered" label (mapcar #'cadr items)))))
      (call-interactively (nth 2 item)))))

(defmacro omnigent-integration-answering (answers &rest body)
  "Evaluate BODY and answer its prompts from ANSWERS.
ANSWERS is a list of (MATCHER . ANSWER) pairs.  MATCHER is a regexp that
matches the prompt text, or :menu to choose a Transient row menu item by
its label, or the symbol of a Transient prefix whose ANSWER lists the keys
to press in it, one key each time the menu opens.  Otherwise ANSWER is the
reply, or a function called with the prompt and its choices.  For a text
prompt, the function gets the initial input in place of choices.  A prompt
that no MATCHER matches fails the test."
  (declare (indent 1) (debug (form body)))
  `(let ((omnigent-integration--answers
          (mapcar
           (lambda (entry)
             (cond
              ((eq (car entry) :menu)
               (cons "\\`Menu " (cdr entry)))
              ((symbolp (car entry))
               (cons (car entry) (copy-sequence (cdr entry))))
              (t
               entry)))
           ,answers)))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt choices &rest _)
                  (omnigent-integration--answer prompt choices)))
               ((symbol-function 'completing-read-multiple)
                (lambda (prompt choices &rest _)
                  (let ((answer
                         (omnigent-integration--answer prompt
                                                       choices)))
                    (if (listp answer)
                        answer
                      (list answer)))))
               ((symbol-function 'read-string)
                (lambda (prompt &optional initial &rest _)
                  (omnigent-integration--answer prompt initial)))
               ((symbol-function 'read-from-minibuffer)
                (lambda (prompt &optional initial &rest _)
                  (omnigent-integration--answer prompt initial)))
               ((symbol-function 'read-file-name)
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

(defun omnigent-integration-press (keys &optional prefix)
  "Run the command bound to KEYS in the current buffer, as the user would.
KEYS is a string for `kbd'.  PREFIX is the prefix argument, such as (4)
for \\[universal-argument].  Fail the test if KEYS has no binding."
  (let ((command (key-binding (kbd keys))))
    (unless (commandp command)
      (ert-info
       ((format "Keys %s invoke a command in the current buffer"
                keys))
       (ert-fail
        (list "No command bound to keys" keys (buffer-name)))))
    (setq last-command-event (aref (kbd keys) 0))
    (let ((current-prefix-arg prefix))
      (call-interactively command))))

(defun omnigent-integration-run-command (command &optional prefix)
  "Run COMMAND with PREFIX as the user would with \\[execute-extended-command].
Use this for commands that have no key binding in the current buffer."
  (unless (commandp command)
    (ert-info
     ((format "Command %s supports interactive invocation" command)) (ert-fail (list "Not an interactive command" command))))
  (let ((current-prefix-arg prefix))
    (call-interactively command)))

(defun omnigent-integration-search
    (command prompt query pattern &optional answers)
  "Run COMMAND, type QUERY at PROMPT and select a result matching PATTERN.
Use ANSWERS for any subsequent confirmation prompts."
  (let*
      ((omnigent-integration--answers answers)
       selected
       (completing-read-function
        (lambda (actual table &rest args)
          (ert-info
           ((format "Search for %S at %S and select %S"
                    query
                    prompt
                    pattern))
           (should (equal actual prompt))
           (let ((minibuffer-setup-hook
                  (remq
                   #'omnigent-integration-runner--reject-minibuffer
                   (copy-sequence minibuffer-setup-hook))))
             ;; Capture the result after the picker's setup hooks have run.
             ;; Returning it directly avoids waiting for keyboard input in CI.
             (setq selected
                   (catch 'omnigent-search-result
                     (minibuffer-with-setup-hook
                         (:append
                          (lambda ()
                            (insert query)
                            (run-hooks 'post-command-hook)
                            (throw
                             'omnigent-search-result
                             (omnigent-integration--wait
                              (lambda ()
                                (seq-find
                                 (lambda
                                   (item)
                                   (string-match-p pattern item))
                                 (all-completions "" table)))))))
                       (apply #'completing-read-default
                              actual
                              table
                              args)))))))))
    (cl-letf (((symbol-function 'y-or-n-p)
               #'omnigent-integration--answer))
      (omnigent-integration-run-command command)
      (ert-info
       ((format "%s selects a result for %S" command query))
       (omnigent-integration--wait (lambda () selected))))))

(defun omnigent-integration-goto-session-row (id)
  "Move point to the session list row for ID and return the list buffer."
  (let ((position
         (ert-info
          ((format "The session list contains a row for %s" id))
          (omnigent-integration--wait
           (lambda () (omnigent-integration--session-row id))))))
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
     (ert-info
      ((format "Session %s lists PR %s" id number))
      (omnigent-integration--wait
       (lambda ()
         (omnigent-session--refresh-resources t)
         (omnigent-integration--pull-request-row id number))
       65)))
    (current-buffer)))

(defun omnigent-integration-row-action (id label &optional answers)
  "Choose LABEL from the row menu of session ID with the x key.
Answer later prompts from ANSWERS, as `omnigent-integration-answering' does."
  (with-current-buffer (omnigent-integration-goto-session-row id)
    (omnigent-integration-answering (cons (cons :menu label) answers)
      (omnigent-integration-press "x"))))

(defun omnigent-integration-pr-action
    (id number label &optional answers)
  "Choose LABEL from the menu of pull request NUMBER under session ID.
Answer later prompts from ANSWERS, as `omnigent-integration-answering' does."
  (with-selected-window (get-buffer-window "*omnigent-sessions*")
    (omnigent-integration-goto-pr-row id number)
    (let (omnigent-integration--asked)
      (omnigent-integration-answering (cons
                                       (cons :menu label) answers)
        (omnigent-integration-press "x")
        ;; The server supplies the menu and merge methods asynchronously.
        (dolist (matcher (cons "^Menu " (mapcar #'car answers)))
          (ert-info
           ((format "PR %s action %s prompts for %s"
                    number
                    label
                    matcher))
           (omnigent-integration--wait
            (lambda ()
              (seq-some
               (lambda (prompt) (string-match-p matcher prompt))
               omnigent-integration--asked)))))))))

(defun omnigent-integration-open-pr-diff (id number)
  "Open the diff of pull request NUMBER under session ID and return it.
Wait until the diff buffer has a patch."
  (with-current-buffer (omnigent-integration-goto-pr-row id number)
    (omnigent-session-pull-request-diff))
  (ert-info
   ((format "The diff for PR %s contains changes" number))
   (omnigent-integration--wait
    (lambda ()
      (when-let* ((buffer
                   (omnigent-integration--diff-buffer
                    id (omnigent-integration--pr-url number))))
        (and (> (buffer-size buffer) 0) buffer))))))

(defun omnigent-integration-compose (id text)
  "Open session ID and type TEXT at the end of its composer.
Return the conversation buffer."
  (let ((buffer (omnigent-conversation-open id)))
    (with-current-buffer buffer
      (ert-info
       ("The conversation is ready for input")
       (omnigent-integration--wait #'omnigent-conversation-ready-p))
      (goto-char (point-max))
      (insert text))
    buffer))

(defun omnigent-integration-send (id text)
  "Type TEXT in the composer of session ID and send it with C-c C-c.
Return the conversation buffer."
  (with-current-buffer (omnigent-integration-compose id text)
    (omnigent-integration-press "C-c C-c")
    (current-buffer)))

(defun omnigent-integration-mock-reply
    (run match responses &optional required-tools)
  "Make RUN's mock model answer prompts that contain MATCH with RESPONSES.
RESPONSES is a list of response alists for the mock's /mock/configure
route, such as ((text . \"Done\") (stream . t)).  Match calls offering REQUIRED-TOOLS,
which defaults to [\"exec_command\"].  Use [] for a worker without tools."
  (omnigent-integration--post-json
   (concat (omnigent-integration-run-mock-url run) "/mock/configure")
   `((match . ,match)
     (required_tools . ,(or required-tools ["exec_command"]))
     (responses . ,(vconcat responses)))))

(provide 'omnigent-integration-steps)

;;; omnigent-integration-steps.el ends here
