;;; omnigent-queue-test.el --- Queued message checks -*- lexical-binding: t; -*-
(require 'ert)
(require 'cl-lib)
(require 'omnigent)

(defmacro omnigent-queue-test--with-session (&rest body)
  "Run BODY in a running conversation that records posted messages.
Bind `posted' to the list of posted texts and `callbacks' to their callbacks."
  (declare (indent 0))
  `(with-temp-buffer
     (setq
      omnigent-conversation-session-id "session"
      omnigent-conversation--status "running"
      omnigent-conversation--items (make-hash-table :test 'equal)
      omnigent-conversation--prompt-start (copy-marker (point-min)))
     (let ((posted nil)
           (callbacks nil)
           (omnigent-conversation-default-delivery 'steer))
       (cl-letf (((symbol-function
                   'omnigent-transport-post-session-event)
                  (lambda (_id data cb)
                    (setq posted
                          (append
                           posted
                           (list
                            (cdr
                             (assoc
                              "text"
                              (aref
                               (cdr
                                (assoc
                                 "content" (cdr (assoc "data" data))))
                               0))))))
                    (setq callbacks (append callbacks (list cb)))))
                 ((symbol-function 'run-at-time)
                  (lambda (&rest _) (timer-create))))
         ,@body))))

(defun omnigent-queue-test--send (text &optional invert)
  "Type TEXT in the composer and send it, inverting delivery if INVERT."
  (goto-char (point-max))
  (insert text)
  (omnigent-conversation-send invert))

(defun omnigent-queue-test--texts ()
  "Return the texts of the queued messages."
  (mapcar
   (lambda (entry) (alist-get 'text entry))
   omnigent-conversation--queue))

(ert-deftest omnigent-queue-delivery-mode-and-prefix ()
  "Steer by default during a turn, and queue with a prefix argument."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "now")
    (should (equal posted '("now")))
    (funcall (car callbacks) 202 '((queued . t) (pending_id . "p1")))
    (omnigent-queue-test--send "later" t)
    (should (equal posted '("now")))
    (should (equal (omnigent-queue-test--texts) '("later")))
    (should
     (string-empty-p
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))))))

(ert-deftest omnigent-queue-default-queue-inverts ()
  "With queue as the default, a prefix argument steers instead."
  (omnigent-queue-test--with-session
    (let ((omnigent-conversation-default-delivery 'queue))
      (omnigent-queue-test--send "later")
      (should (equal (omnigent-queue-test--texts) '("later")))
      (omnigent-queue-test--send "now" t)
      (should (equal posted '("now"))))))

(ert-deftest omnigent-queue-idle-sends-immediately ()
  "Both modes send at once when no turn is running."
  (omnigent-queue-test--with-session
    (setq omnigent-conversation--status "idle")
    (omnigent-queue-test--send "first" t)
    (should (equal posted '("first")))
    (should-not omnigent-conversation--queue)))

(ert-deftest omnigent-queue-drains-one-per-turn ()
  "Post the first queued message when the turn ends, then wait for its turn."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (omnigent-queue-test--send "b" t)
    (omnigent--conversation-queue-drain)
    (should-not posted)
    (setq omnigent-conversation--status "idle")
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a")))
    (funcall (car callbacks) 202 '((item_id . "i1")))
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a")))
    (should (equal (omnigent-queue-test--texts) '("b")))))

(ert-deftest omnigent-queue-hold-from-edited-message ()
  "Hold the edited message and everything after it, not the ones before."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (omnigent-queue-test--send "b" t)
    (omnigent-queue-test--send "c" t)
    (setf (alist-get 'state (nth 1 omnigent-conversation--queue))
          'editing)
    (should-not
     (omnigent-conversation--queue-held
      (nth 0 omnigent-conversation--queue)))
    (should
     (omnigent-conversation--queue-held
      (nth 2 omnigent-conversation--queue)))
    (should
     (equal
      (mapcar
       #'omnigent-conversation--queue-label
       omnigent-conversation--queue)
      '("queued" "editing" "held")))
    (setq omnigent-conversation--status "idle")
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a")))
    (setq omnigent-conversation--queue-awaiting-turn nil)
    (funcall (car callbacks) 202 '((item_id . "i1")))
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a")))))

(ert-deftest omnigent-queue-pause-on-interrupt ()
  "Pause the queue after an interrupt until the user resumes it."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (omnigent-conversation--event "session.interrupted" nil)
    (should omnigent-conversation--queue-paused)
    (should
     (equal
      (omnigent-conversation--queue-label
       (car omnigent-conversation--queue))
      "paused"))
    (setq omnigent-conversation--status "idle")
    (omnigent--conversation-queue-drain)
    (should-not posted)
    (setq omnigent-conversation--queue-paused nil)
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a")))))

(ert-deftest omnigent-queue-steer-all-with-empty-composer ()
  "A prefix send with an empty composer steers every unheld queued message."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (omnigent-queue-test--send "b" t)
    (omnigent-conversation-send t)
    (should (equal posted '("a")))
    (funcall (car callbacks) 202 '((queued . t) (pending_id . "p1")))
    (omnigent--conversation-queue-drain)
    (should (equal posted '("a" "b")))
    (should-not omnigent-conversation--queue)))

(ert-deftest omnigent-queue-rejected-send-returns-to-queue ()
  "Put a rejected queued message back at the head and pause the queue."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (setq omnigent-conversation--status "idle")
    (omnigent--conversation-queue-drain)
    (goto-char (point-max))
    (insert "a draft")
    (funcall (car callbacks) 400 nil)
    (should (equal (omnigent-queue-test--texts) '("a")))
    (should omnigent-conversation--queue-paused)
    (should
     (equal
      (buffer-substring-no-properties
       omnigent-conversation--prompt-start (point-max))
      "a draft"))))

(ert-deftest omnigent-queue-edit-header ()
  "Show both queue edit commands in the header."
  (with-temp-buffer
    (omnigent-queue-edit-mode)
    (should (string-match-p "C-c C-c" header-line-format))
    (should (string-match-p "C-c C-k" header-line-format))))

(ert-deftest omnigent-queue-edit-commit-keeps-place ()
  "Edit a queued message and its attachments as in the composer.
The editor shows the attachments in a block, completes @ mentions, lets
DEL remove an attachment, and saves the text, paths and prompt in place."
  (omnigent-queue-test--with-session
    (setq omnigent-conversation--queue
          (list
           (list
            (cons 'state 'queued)
            (cons 'text "old\n\n[Attached (files): f]")
            (cons 'paths '("f"))
            (cons 'prompt "old"))
           (list (cons 'state 'queued) (cons 'text "z"))))
    (let ((source (current-buffer))
          (entry (car omnigent-conversation--queue))
          (omnigent--file-search-support
           (list
            omnigent-transport--generation
            (cons (list "session") 'unsupported))))
      (cl-letf (((symbol-function 'pop-to-buffer) #'set-buffer)
                ((symbol-function 'omnigent--conversation-queue-entry-at-point)
                 (lambda () entry)))
        (omnigent-conversation-queue-edit))
      (should (derived-mode-p 'omnigent-queue-edit-mode))
      (should (equal omnigent-conversation-session-id "session"))
      (should (equal (omnigent--attachment-paths) '("f")))
      (should
       (equal
        (buffer-substring-no-properties
         (point-min) (car (omnigent--attachment-bounds)))
        "old"))
      (puthash
       "" '(((name . "README.md"))) omnigent--file-completion-cache)
      (goto-char (point-min))
      (delete-region (point-min) (car (omnigent--attachment-bounds)))
      (insert "new @READ")
      (let ((completion-in-region-function #'completion--in-region)
            (completion-cycle-threshold nil))
        (completion-at-point))
      (should (equal (omnigent--attachment-paths) '("f" "README.md")))
      ;; Delete the first attachment from just after its name.
      (goto-char (car (omnigent--attachment-bounds)))
      (search-forward ": f")
      (call-interactively (key-binding (kbd "DEL")))
      (should (equal (omnigent--attachment-paths) '("README.md")))
      (let ((edit (current-buffer)))
        (cl-letf (((symbol-function 'quit-window) #'ignore))
          (omnigent-queue-edit-commit))
        (should-not (buffer-live-p edit)))
      (set-buffer source)
      (should
       (equal
        (omnigent-queue-test--texts)
        '("new \n\n[Attached (files): README.md]" "z")))
      (should (equal (alist-get 'paths entry) '("README.md")))
      (should (equal (alist-get 'prompt entry) "new "))
      (should (eq (alist-get 'state entry) 'queued)))))

(ert-deftest omnigent-queue-echo-help-at-point ()
  "Repeat queue help on the prompt and stay silent outside it."
  (with-temp-buffer
    (insert
     (propertize "ab"
                 'omnigent-conversation-queue-entry
                 t
                 'help-echo
                 "queue keys")
     "c")
    (let (messages)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (push (apply #'format fmt args) messages))))
        (dolist (position '(1 2 3))
          (goto-char position)
          (omnigent--conversation-queue-echo-help)))
      (should (equal messages '("queue keys" "queue keys"))))))

(ert-deftest omnigent-queue-delete-at-point ()
  "Delete the queued message under point through its rendered keymap."
  (omnigent-queue-test--with-session
    (omnigent-queue-test--send "a" t)
    (let ((entry (car omnigent-conversation--queue)))
      (insert
       (propertize "x" 'omnigent-conversation-queue-entry entry))
      (backward-char)
      (omnigent-conversation-queue-delete)
      (should-not omnigent-conversation--queue))))

;;; omnigent-queue-test.el ends here
