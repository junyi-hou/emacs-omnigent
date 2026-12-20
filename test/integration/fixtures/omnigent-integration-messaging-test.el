;;; omnigent-integration-messaging-test.el --- Check the messaging journey -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration--check-message-history (texts)
  "Check that each of TEXTS appears once, in order, in read-only history."
  (let ((previous (point-min)))
    (dolist (text texts)
      (let ((position (omnigent-integration--message-position text)))
        (should position)
        (should (<= previous position))
        (should
         (= (how-many (regexp-quote text) (point-min) (point-max)) 1))
        (should (get-text-property position 'read-only))
        (setq previous (+ position (length text)))))))

(defun omnigent-integration--check-messaging-history (history)
  "Check HISTORY when the queued prompt can share the active response."
  (pcase-let ((`(,prompt
                 ,first-reply
                 ,follow-up
                 ,queued-prompt
                 ,queue-reply
                 ,final-reply)
               history))
    (let ((queue-position
           (omnigent-integration--message-position queue-reply))
          (final-position
           (omnigent-integration--message-position final-reply)))
      (should final-position)
      (omnigent-integration--check-message-history
       (append
        (list prompt first-reply follow-up)
        (if (and queue-position
                 (equal
                  (get-text-property
                   queue-position 'omnigent-conversation-item-id)
                  (get-text-property
                   final-position 'omnigent-conversation-item-id)))
            (list queue-reply final-reply queued-prompt)
          (list queued-prompt final-reply)))))))

(defun omnigent-integration--check-live-messaging (id history)
  "Send and receive HISTORY in the current conversation for ID."
  (pcase-let ((`(,prompt
                 ,first-reply
                 ,follow-up
                 ,queued-prompt
                 ,_queue-reply
                 ,final-reply)
               history))
    (goto-char (point-max))
    (should (equal (buffer-substring (- (point) 2) (point)) "> "))
    (should-error
     (delete-region (- (point) 2) (- (point) 1))
     :type 'text-read-only)
    (insert "Messaging fixture first prompt")
    (funcall #'newline nil 1)
    (insert "  Keep this indentation: ≥ →")
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Wait for the first partial reply")
     (omnigent-integration--wait
      (lambda ()
        (omnigent-integration--message-position
         "**Streaming reply**"))))
    (should-not (omnigent-integration--message-position first-reply))
    (should
     (omnigent-integration--message-position
      "codex-native-ui:\n**Streaming reply**"))
    (font-lock-ensure)
    (should-not
     (get-text-property
      (+
       2
       (omnigent-integration--message-position "**Streaming reply**"))
      'font-lock-face))
    (should
     (omnigent-integration--message-position
      (concat "You:\n" prompt)))
    (should (string-suffix-p "> " (buffer-string)))
    (ert-info
     ("Wait for the running session row and conversation spinner")
     (omnigent-integration--wait
      (lambda ()
        (and (omnigent-integration--session-row-spinner id)
             (member
              (overlay-get
               omnigent-conversation--busy-overlay 'before-string)
              '("|" "/" "-" "\\"))))))
    (goto-char (point-max))
    (insert follow-up)
    (backward-char 2)
    (omnigent-integration--wait
     (lambda ()
       (omnigent-integration--message-position
        "**Streaming reply** gives Emacs time")))
    (should (string-suffix-p (concat "> " follow-up) (buffer-string)))
    (should (= (- (point-max) (point)) 2))
    (let* ((window (selected-window))
           (reading (omnigent-integration--message-position prompt)))
      (goto-char reading)
      (set-window-start window reading)
      (omnigent-integration--wait
       (lambda ()
         (omnigent-integration--message-position
          "show an update while")))
      (should (= (point) reading))
      (should (= (window-start window) reading)))
    (ert-info
     ("Wait for the first completed reply and spinner to clear")
     (omnigent-integration--wait
      (lambda ()
        (and (omnigent-integration--message-position first-reply)
             (eq
              (omnigent-integration--session-row-face id)
              'omnigent-session-idle)
             (not (omnigent-integration--session-row-spinner id))
             (equal
              (overlay-get
               omnigent-conversation--busy-overlay 'before-string)
              " ")))))
    (font-lock-ensure)
    (let ((bold-word
           (+ 2
              (omnigent-integration--message-position
               "**Streaming reply**"))))
      (should
       (memq
        'markdown-bold-face
        (append
         (ensure-list (get-text-property bold-word 'face))
         (ensure-list
          (get-text-property bold-word 'font-lock-face))))))
    (goto-char (point-max))
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Wait for the follow-up to start streaming")
     (omnigent-integration--wait
      (lambda ()
        (omnigent-integration--message-position
         "Queue phase starts"))))
    (goto-char (point-max))
    (insert queued-prompt)
    (omnigent-integration-press "C-c C-c")
    (ert-info
     ("Observe the message in the queue")
     (let ((queued
            (omnigent-integration--wait
             (lambda ()
               (and (string-suffix-p "\n\n> " (buffer-string))
                    (omnigent-integration--message-position
                     (concat "[steering] > " queued-prompt)))))))
       (should (get-text-property queued 'read-only))
       (should
        (< (omnigent-integration--message-position
            "Queue phase starts")
           queued))
       (should
        (string-suffix-p
         (concat
          "[steering] > " queued-prompt "\n\n> ")
         (buffer-string)))))
    (ert-info
     ("Reconnect during the final reply")
     (omnigent-integration--wait
      (lambda ()
        (omnigent-integration--message-position
         "Final reply starts")))
     (should-not (omnigent-integration--message-position final-reply))
     (goto-char (point-max))
     (insert "Unsent recovery draft")
     (omnigent-integration-press "C-c C-r")
     (should-not buffer-read-only)
     (insert " stays editable")
     (omnigent-integration--wait #'omnigent-conversation-ready-p)
     (should
      (string-suffix-p
       "> Unsent recovery draft stays editable" (buffer-string))))
    (ert-info
     ("Wait for both replies and the idle session row")
     (omnigent-integration--wait
      (lambda ()
        (and (omnigent-integration--message-position final-reply)
             (eq
              (omnigent-integration--session-row-face id)
              'omnigent-session-idle)
             (not (omnigent-integration--session-row-spinner id))))))
    (should-not
     (omnigent-integration--message-position "[steering] >"))
    (omnigent-integration--check-messaging-history history)
    (should
     (= (how-many "before the last part of this reply arrives"
                  (point-min)
                  (point-max))
        1))))

(defun omnigent-integration--post-assistant-image (id)
  "Post a completed assistant message with an image to session ID.
The mock model replies with text and tool calls only.  Assistant image
parts come from outside a model turn, such as an imported session, so
post the item as that source would."
  (omnigent-integration--post-json
   (concat omnigent-server-url "/v1/sessions/" id "/events")
   '((type . "external_conversation_item")
     (data
      .
      ((item_type . "message")
       (item_data
        .
        ((role . "assistant")
         (agent . "codex-native-ui") (phase . "final_answer")
         (content
          .
          [((type . "output_text")
            (text . "Before the screenshot."))
           ((type . "input_image")
            (filename . "screenshot.png")
            (image_url
             .
             "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jX2cAAAAASUVORK5CYII="))
           ((type . "output_text")
            (text . "After the screenshot."))]))))))))

(defun omnigent-integration--check-assistant-image ()
  "Check the image and its surrounding text in the current transcript.
Find the image between its two text parts, because rendered Markdown
may change the text between them."
  (let* ((before "Before the screenshot.")
         (after "After the screenshot.")
         (image
          (condition-case err
              (omnigent-integration--wait
               (lambda ()
                 (redisplay t)
                 (when-let* ((start
                              (omnigent-integration--message-position
                               before))
                             (end
                              (omnigent-integration--message-position
                               after)))
                   (seq-find
                    (lambda (position)
                      (eq (car-safe (get-text-property position 'display))
                          'image))
                    (number-sequence start end)))))
            (ert-test-failed
             (message "Transcript end: %S"
                      (buffer-substring-no-properties
                       (max (point-min) (- (point-max) 600))
                       (point-max)))
             (signal (car err) (cdr err))))))
    (should (= (how-many (regexp-quote before) (point-min) (point-max)) 1))
    (should (get-text-property image 'read-only))
    (let ((display (get-text-property image 'display)))
      (should (eq (image-property display :type) 'png))
      (should (> (car (image-size display t)) 0)))))

(defconst omnigent-integration--workspace-image-png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jX2cAAAAASUVORK5CYII=")
  "Bytes of a one-pixel PNG image.")

(defun omnigent-integration--rendered-image (text)
  "Return the image displayed over TEXT in the conversation, or nil.
Redisplay first, because the conversation renders Markdown when the
frame shows it."
  (redisplay t)
  (when-let* ((start (omnigent-integration--message-position text))
              (display (get-text-property start 'display)))
    (and (eq (car-safe display) 'image) display)))

(defun omnigent-integration--check-messaging-disconnect
    (id buffer host)
  "Check disconnect with an active conversation BUFFER and remote HOST.
Use a pending REST request for session ID to check callback invalidation."
  (let* ((stream
          (buffer-local-value 'omnigent-conversation--stream buffer))
         (sse (omnigent-stream-process stream))
         (ws
          (omnigent-integration--wait
           (lambda ()
             (when (omnigent-session-updates-connected
                    omnigent-sessions-updates)
               (omnigent-session-updates-websocket
                omnigent-sessions-updates)))))
         callback-called)
    (should (process-live-p sse))
    (should (websocket-openp ws))
    (should (process-live-p host))
    (let ((request
           (omnigent-transport-get-session
            id (lambda (_status _body) (setq callback-called t)))))
      (unwind-protect
          (progn
            (should (buffer-live-p request))
            (should-not callback-called)
            (omnigent-disconnect)
            (omnigent-integration--wait
             (lambda ()
               (and (not (buffer-live-p request))
                    (not (websocket-openp ws))
                    (not (process-live-p host)))))
            (should-not callback-called)
            (should-not (process-live-p sse))
            (should-not (buffer-live-p buffer)))
        (when (buffer-live-p request)
          (kill-buffer request))))))

(ert-deftest omnigent-integration-messaging ()
  "Send messages, watch replies stream, reopen the session, and disconnect.
The images test below covers replies that show images."
  (unless (executable-find "codex")
    (error "The messaging integration test requires codex on PATH"))
  (omnigent-integration-with-run
   run
   (let*
       ((omnigent-server-url
         (omnigent-integration-run-server-url run))
        (process-environment
         (omnigent-integration-run-environment run))
        (omnigent-auth-token-function nil)
        (omnigent-open-session-list-on-connect t)
        (prompt
         "Messaging fixture first prompt\n  Keep this indentation: ≥ →")
        (follow-up "Messaging fixture follow-up")
        (queued-prompt "Messaging fixture queued prompt")
        (queue-reply
         "Queue phase starts and leaves time for another message to arrive while this model response is still streaming.")
        (first-reply
         "**Streaming reply** gives Emacs time to show an update while the user edits a draft and then reads the final reply.")
        (final-reply
         "Final reply starts and gives Emacs time to reconnect before the last part of this reply arrives.")
        (mock (omnigent-integration-run-mock-url run)))
     (omnigent-integration--post-json
      (concat mock "/mock/configure")
      `((match . "Messaging fixture")
        (required_tools . ["exec_command"])
        (responses
         .
         [((text . ,first-reply)
           (stream . t)
           (chunk_delay . 0.35))
          ((text . ,queue-reply) (stream . t) (chunk_delay . 0.35))
          ((text . ,final-reply)
           (stream . t)
           (chunk_delay . 0.35))])))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Messaging journey"))
                    (host
                     (car (omnigent-integration-run-processes run)))
                    (buffer
                     (omnigent-integration--open-session-row id))
                    (history
                     (list
                      prompt
                      first-reply
                      follow-up
                      queued-prompt
                      queue-reply
                      final-reply)))
               (with-current-buffer buffer
                 (condition-case err
                     (omnigent-integration--check-live-messaging
                      id history)
                   (error
                    (message "Conversation transcript:\n%s"
                             (buffer-string))
                    (message
                     "Point %S, prompt start %S, selected window %S, windows %S"
                     (point) omnigent-conversation--prompt-start
                     (selected-window)
                     (mapcar
                      (lambda (window)
                        (list window (window-point window)))
                      (get-buffer-window-list nil nil t)))
                    (signal (car err) (cdr err)))))
               (kill-buffer buffer)
               (let ((reopened
                      (omnigent-integration--open-session-row id)))
                 (with-current-buffer reopened
                   (omnigent-integration--check-messaging-history
                    history)
                   (should (string-suffix-p "> " (buffer-string))))
                 (omnigent-integration--check-messaging-disconnect
                  id reopened host))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(ert-deftest omnigent-integration-messaging-images ()
  "Read a reply that shows a workspace image, and open the image.
Journeys, in order:
1. Ask the agent, read its reply that links a workspace image, and see
   the image inline.
2. See a link to a missing image stay text.
3. Press RET on the image to open the file in a read-only buffer.
4. See a later assistant message with an embedded image render below
   the reply, while the cursor stays earlier in the transcript.
5. Reopen the session and see the image again."
  (unless (executable-find "codex")
    (error "The messaging integration test requires codex on PATH"))
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (workspace
           (file-name-as-directory
            (expand-file-name
             "image-workspace" (omnigent-integration-run-root run))))
          (shown "![Build chart](chart.png)")
          (missing "![Old chart](missing.png)"))
     (make-directory workspace t)
     (let ((coding-system-for-write 'no-conversion))
       (write-region omnigent-integration--workspace-image-png nil
                     (expand-file-name "chart.png" workspace)
                     nil 'silent))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Messaging images journey" nil workspace))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (omnigent-integration-mock-reply
                  run "Workspace image fixture"
                  `(((text . ,(concat "Here is the chart:\n\n" shown
                                      "\n\nThe old one is gone:\n\n"
                                      missing))
                     (stream . t))))
                 (goto-char (point-max))
                 (insert "Workspace image fixture: show the chart")
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("See the workspace image inline in the reply")
                  (let ((image
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--rendered-image shown)))))
                    (should (eq (image-property image :type) 'png))
                    ;; Emacs may scale the image for the display.
                    (let ((width (car (image-size image t nil))))
                      (should (> width 0))
                      (should
                       (<= width
                           (window-body-width
                            (get-buffer-window buffer) t))))))
                 (ert-info
                  ("Keep a link to a missing image as text")
                  (omnigent-integration--wait
                   (lambda ()
                     (redisplay t)
                     (let ((start
                            (omnigent-integration--message-position
                             missing)))
                       (and start
                            (eq (gethash "missing.png"
                                         omnigent-conversation--images)
                                'failed)))))
                  (should-not
                   (omnigent-integration--rendered-image missing)))
                 (ert-info
                  ("Press RET on the image to open the file")
                  (goto-char
                   (omnigent-integration--message-position shown))
                  (omnigent-integration-press "RET")
                  (let ((preview
                         (omnigent-integration--wait
                          (lambda ()
                            (seq-find
                             (lambda (candidate)
                               (equal
                                (buffer-local-value
                                 'omnigent--workspace-file-source
                                 candidate)
                                (list omnigent-transport--generation
                                      id "chart.png")))
                             (buffer-list))))))
                    (unwind-protect
                        (with-current-buffer preview
                          (should buffer-read-only)
                          (should (derived-mode-p 'image-mode))
                          (should (eq (window-buffer (selected-window))
                                      preview)))
                      (kill-buffer preview))))
                 (ert-info
                  ("Render a later image message below the reply")
                  ;; Keep the cursor in the earlier reply, where a
                  ;; reader would be, while the new message renders.
                  (goto-char
                   (omnigent-integration--message-position shown))
                  (set-window-point
                   (get-buffer-window buffer)
                   (point))
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-conversation-ready-p)
                          (equal omnigent-conversation--status "idle"))))
                  (omnigent-integration--post-assistant-image id)
                  (omnigent-integration--check-assistant-image)
                  (let ((reply
                         (omnigent-integration--message-position
                          "Here is the chart:"))
                        (later
                         (omnigent-integration--message-position
                          "Before the screenshot.")))
                    (should reply)
                    (should (< reply later))
                    (should
                     (= (how-many "Before the screenshot\\."
                                  (point-min) (point-max))
                        1))
                    (should
                     (= (how-many "After the screenshot\\."
                                  (point-min) (point-max))
                        1)))))
               (kill-buffer buffer)
               (ert-info
                ("Reopen the session and see the image again")
                (with-current-buffer
                    (omnigent-integration--open-session-row id)
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--rendered-image shown)))))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(ert-deftest omnigent-integration-messaging-embedded-image ()
  "Read an assistant message with an embedded image.
Journeys, in order:
1. See an image embedded in an assistant message.
2. Reopen the session and see the image again."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Embedded image journey"))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (ert-info
                  ("See an image embedded in an assistant message")
                  (omnigent-integration--wait
                   #'omnigent-conversation-ready-p)
                  (omnigent-integration--post-assistant-image id)
                  (omnigent-integration--check-assistant-image)))
               (kill-buffer buffer)
               (ert-info
                ("Reopen the session and see the image again")
                (with-current-buffer
                    (omnigent-integration--open-session-row id)
                  (omnigent-integration--check-assistant-image)))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

;;; omnigent-integration-messaging-test.el ends here
