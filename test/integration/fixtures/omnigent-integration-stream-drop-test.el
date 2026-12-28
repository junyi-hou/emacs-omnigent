;;; omnigent-integration-stream-drop-test.el --- Check automatic stream recovery -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--committed-transcript (id)
  "Read server items for ID and return their visible labels and text."
  (let ((page
         (omnigent-integration--get-json
          (format "/v1/sessions/%s/items?order=asc" id))))
    (ert-info
     ("One page contains the complete server transcript")
     (should (eq (alist-get 'has_more page) :false)))
    (delq
     nil
     (mapcar
      (lambda (item)
        (unless (eq (alist-get 'is_meta item) t)
          (pcase (alist-get 'type item)
            ("resource_event" nil)
            ("error"
             (ert-info
              ("Each message has text for the transcript comparison")
              (should (stringp (alist-get 'message item))))
             (cons "Error" (alist-get 'message item)))
            ("message"
             (cons
              (if (equal (alist-get 'role item) "user")
                  "You"
                "codex-native-ui")
              (let ((content (alist-get 'content item)))
                (if (stringp content)
                    content
                  (mapconcat
                   (lambda (part) (alist-get 'text part)) content
                   "")))))
            (type
             (ert-info
              ("The server history contains only supported item types")
              (ert-fail
               (list "Unexpected server item" type item)))))))
      (alist-get 'data page)))))

(defun omnigent-integration--warm-up-stream (id prompt reply)
  "Send PROMPT in session ID and wait for REPLY and an idle session."
  (goto-char (point-max))
  (insert prompt)
  (omnigent-integration-press "C-c C-c")
  (ert-info
   ("The warmup reply finishes and the session becomes idle")
   (omnigent-integration--wait
    (lambda ()
      (and (omnigent-integration--message-position reply)
           (not (omnigent-conversation--busy-p))
           (eq
            (omnigent-integration--session-row-face id)
            'omnigent-session-idle))))))

(defun omnigent-integration--status-section-text ()
  "Return the text of the current conversation's status section.
The section starts at the first status block after the pending messages
and ends at the composer."
  (let ((end (marker-position omnigent-conversation--composer-label)))
    (buffer-substring-no-properties
     (or (text-property-not-all
          omnigent-conversation--pending-start
          end
          'omnigent-conversation-block
          nil)
         end)
     end)))

(ert-deftest omnigent-integration-stream-drop-visible-idle ()
  "Reconnect a visible idle conversation without sending a prompt."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (prompt "Visible idle recovery warmup")
         (reply "Ready for an idle drop."))
     (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id
                    (omnigent-integration--mock-session
                     run "Visible idle recovery")))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (omnigent-integration--warm-up-stream
                  id prompt reply)
                 (let ((idle-stream omnigent-conversation--stream))
                   (ert-info
                    ("Reconnect a visible idle conversation after a drop")
                    (let ((attempt
                           (omnigent-stream-attempt idle-stream)))
                      (delete-process
                       (omnigent-stream-process idle-stream))
                      (omnigent-integration--wait
                       (lambda ()
                         (and
                          (> (omnigent-stream-attempt idle-stream)
                             attempt)
                          (process-live-p
                           (omnigent-stream-process idle-stream))
                          (not
                           omnigent-conversation--loading))))))))))
         (omnigent-disconnect))))))

(ert-deftest omnigent-integration-stream-drop-hidden-and-streaming ()
  "Reconnect on send after a hidden drop and recover the reply midstream."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (first-prompt "Stream drop fixture warmup")
          (first-reply "Ready for the numbered reply.")
          (second-prompt
           "Stream drop fixture send the numbered reply")
          (second-reply
           (mapconcat (lambda (index)
                        (format "section%02d" index))
                      (number-sequence 1 24)
                      " "))
          (draft "Unsent recovery draft"))
     (omnigent-integration-mock-reply
      run "Stream drop fixture"
      `(((text . ,first-reply))
        ((text . ,second-reply) (stream . t) (chunk_delay . 0.65))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id
                    (omnigent-integration--mock-session
                     run "Stream drop journey")))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (omnigent-integration--warm-up-stream
                  id first-prompt first-reply)
                 (let ((idle-stream omnigent-conversation--stream)
                       (conversation (current-buffer)))
                   (ert-info
                    ("Wait for a prompt after a hidden idle drop")
                    (dolist (window
                             (get-buffer-window-list
                              conversation nil t))
                      (set-window-buffer
                       window (get-buffer-create "*scratch*")))
                    (delete-process
                     (omnigent-stream-process idle-stream))
                    (omnigent-integration--wait
                     (lambda ()
                       (not (omnigent-stream-process idle-stream))))
                    (should-not (omnigent-stream-timer idle-stream)))
                   (ert-info
                    ("The composer stays editable after a hidden stream drops")
                    (should-not buffer-read-only))
                   (goto-char (point-max))
                   (insert second-prompt)
                   ;; Only the prompt-triggered connection uses the shorter limit.
                   (let ((omnigent-transport--stream-max-age 10))
                     (omnigent-conversation-send))
                   (ert-info
                    ("Sending starts a new stream and shows the reconnection status block")
                    (should-not
                     (eq idle-stream omnigent-conversation--stream))
                    (should
                     (string-search
                      "Reconnecting session"
                      (omnigent-integration--status-section-text)))
                    (should
                     (eq
                      (get-text-property
                       0 'face
                       (overlay-get
                        (alist-get
                         "reconnect:"
                         omnigent-conversation--status-overlays
                         nil
                         nil
                         #'equal)
                        'line-prefix))
                      'omnigent-status-running))))
                 (ert-info
                  ("The numbered reply begins streaming after reconnect")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--message-position
                      "section04"))))
                 (ert-info
                  ("The reconnect status clears before the last section arrives")
                  (should-not
                   omnigent-conversation--reconnecting-send)
                  (should-not
                   (string-search
                    "Reconnecting session"
                    (omnigent-integration--status-section-text)))
                  (should-not
                   (omnigent-integration--message-position
                    "section24")))
                 (goto-char (point-max))
                 (insert draft)
                 (backward-char 5)
                 (let* ((stream omnigent-conversation--stream)
                        (process (omnigent-stream-process stream))
                        (attempt (omnigent-stream-attempt stream))
                        (schedule-timer
                         (symbol-function 'run-at-time))
                        (on-error
                         (omnigent-stream-error-callback stream))
                        stream-errors
                        reconnect
                        committed)
                   (setf (omnigent-stream-error-callback stream)
                         (lambda (err)
                           (push err stream-errors)
                           (funcall on-error err)))
                   (ert-info
                    ("Wait for curl to time out during the reply")
                    (should (process-live-p process))
                    ;; Hold this stream's retry until the server commits.
                    (cl-letf
                        (((symbol-function 'run-at-time)
                          (lambda (delay repeat function &rest args)
                            (if (and
                                 (eq
                                  function
                                  #'omnigent-transport--stream-connect)
                                 (eq (car args) stream))
                                (progn
                                  (setq reconnect
                                        (lambda ()
                                          (apply schedule-timer
                                                 delay
                                                 repeat
                                                 function
                                                 args)))
                                  nil)
                              (apply schedule-timer
                                     delay
                                     repeat
                                     function
                                     args)))))
                      (omnigent-integration--wait
                       (lambda ()
                         (and
                          reconnect
                          (not (omnigent-stream-process stream))))))
                    (should-not buffer-read-only)
                    (should (eq (process-status process) 'exit))
                    (should (= (process-exit-status process) 28))
                    (should-not stream-errors)
                    (should-not (omnigent-stream-process stream)))
                   (ert-info
                    ("Read the committed transcript before Emacs reconnects")
                    (omnigent-integration--wait
                     (lambda ()
                       (should
                        (= (omnigent-stream-attempt stream) attempt))
                       (setq
                        committed
                        (omnigent-integration--committed-transcript
                         id))
                       (equal (cdar (last committed)) second-reply)))
                    (should-not
                     (omnigent-integration--message-position
                      "section24"))
                    (should
                     (equal
                      (seq-remove
                       (lambda (entry)
                         (equal (car entry) "Error"))
                       committed)
                      `(("You" . ,first-prompt)
                        ("codex-native-ui" . ,first-reply)
                        ("You" . ,second-prompt)
                        ("codex-native-ui" . ,second-reply)))))
                   (ert-info
                    ("Compare the entire recovered transcript with the server")
                    (setf (omnigent-stream-timer stream)
                          (funcall reconnect))
                    (condition-case nil
                        (omnigent-integration--wait
                         (lambda ()
                           ;; Snapshot recovery can replace the stream.
                           (let ((current-stream
                                  omnigent-conversation--stream))
                             (and
                              current-stream
                              (or (not (eq current-stream stream))
                                  (> (omnigent-stream-attempt
                                      current-stream)
                                     attempt))
                              (process-live-p
                               (omnigent-stream-process
                                current-stream))
                              (not buffer-read-only)
                              (omnigent-integration--message-position
                               "section24")
                              ;; The reply finished while the conversation
                              ;; was hidden, so the row can mark it unread.
                              (memq
                               (omnigent-integration--session-row-face
                                id)
                               '(omnigent-session-idle
                                 omnigent-session-unread))))))
                      (ert-test-failed
                       (let* ((current-stream
                               omnigent-conversation--stream)
                              (current-process
                               (and current-stream
                                    (omnigent-stream-process
                                     current-stream))))
                         (ert-fail
                          (list
                           "Timed out waiting for stream recovery"
                           :original-attempt attempt
                           :stream-replaced
                           (not (eq current-stream stream))
                           :current-attempt
                           (and current-stream
                                (omnigent-stream-attempt
                                 current-stream))
                           :process-status
                           (and current-process
                                (process-status current-process))
                           :read-only buffer-read-only
                           :reply-recovered
                           (and
                            (omnigent-integration--message-position
                             "section24")
                            t)
                           :session-face
                           (omnigent-integration--session-row-face
                            id))))))
                    (should
                     (equal
                      (buffer-substring-no-properties
                       (point-min)
                       omnigent-conversation--request-start)
                      (mapconcat (lambda (entry)
                                   (concat
                                    (car entry)
                                    ":\n"
                                    (cdr entry)
                                    "\n\n"))
                                 committed
                                 "")))
                    (should
                     (string-suffix-p
                      (concat "> " draft) (buffer-string)))
                    (should (= (- (point-max) (point)) 5)))))))
         (omnigent-disconnect))))))

;;; omnigent-integration-stream-drop-test.el ends here
