;;; omnigent-integration-messaging-test.el --- Check the messaging journey -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)
(require 'wid-edit)

(defun omnigent-integration--check-message-history (texts)
  "Check that each of TEXTS appears once, in order, in read-only history."
  (let ((previous (point-min)))
    (dolist (text texts)
      (let ((position (omnigent-integration--message-position text)))
        (ert-info
         ((format
           "The transcript shows %S once, in order and read-only"
           text))
         (should position) (should (<= previous position))
         (should
          (= (how-many (regexp-quote text) (point-min) (point-max))
             1))
         (should (get-text-property position 'read-only)))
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
      (ert-info
       ("The transcript includes the final reply")
       (should final-position))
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
    (ert-info
     ("The composer prompt is visible and protected from deletion")
     (should (equal (buffer-substring (- (point) 2) (point)) "> "))
     (should-error
      (delete-region (- (point) 2) (- (point) 1))
      :type 'text-read-only))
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
    (ert-info
     ("The agent label appears before the full reply arrives")
     (should-not (omnigent-integration--message-position first-reply))
     (should
      (omnigent-integration--message-position
       "codex-native-ui:\n**Streaming reply**")))
    (font-lock-ensure)
    (ert-info
     ("The partial reply still shows raw Markdown")
     (should-not
      (get-text-property
       (+ 2
          (omnigent-integration--message-position
           "**Streaming reply**"))
       'font-lock-face)))
    (ert-info
     ("Sending adds the user message and clears the composer")
     (should
      (omnigent-integration--message-position
       (concat "You:\n" prompt)))
     (should (string-suffix-p "> " (buffer-string))))
    (ert-info
     ("Wait for the running session row and conversation spinner")
     (omnigent-integration--wait
      (lambda ()
        (and (omnigent-integration--session-row-spinner id)
             (member
              (overlay-get
               omnigent-conversation--busy-overlay 'before-string)
              omnigent-indicator-running)))))
    (goto-char (point-max))
    (ert-info
     ("Jump back two prompts to the user message")
     (omnigent-integration-press "M-p" 2)
     (should (looking-at "You:\n")))
    (ert-info
     ("Jump forward to the agent and stop at the last prompt")
     (omnigent-integration-press "M-n")
     (should (looking-at "codex-native-ui:\n"))
     (should-error
      (omnigent-integration-press "M-n")
      :type 'user-error))
    (goto-char (point-max))
    (insert follow-up)
    (backward-char 2)
    (ert-info
     ("The first reply continues to stream while the user types")
     (omnigent-integration--wait
      (lambda ()
        (omnigent-integration--message-position
         "**Streaming reply** gives Emacs time"))))
    (ert-info
     ("The draft and cursor offset survive a streaming update")
     (should
      (string-suffix-p (concat "> " follow-up) (buffer-string)))
     (should (= (- (point-max) (point)) 2)))
    (let* ((window (selected-window))
           (reading (omnigent-integration--message-position prompt))
           (anchor
            (omnigent-integration--message-position "reply** gives")))
      (goto-char anchor)
      (omnigent-integration-press "C-SPC")
      (goto-char reading)
      ;; NOFORCE: the waits below never redisplay, so a forced start
      ;; would last until `delete-process' redisplays during C-c C-r.
      ;; That redisplay would move point from the draft into view.
      (set-window-start window reading t)
      (ert-info
       ("More text arrives while the user has a selection")
       (omnigent-integration--wait
        (lambda ()
          (omnigent-integration--message-position
           "show an update while"))))
      (ert-info
       ("Streaming preserves the selection and window position")
       (should (= (point) reading))
       (should (= (window-start window) reading))
       (should (region-active-p))
       (should (= (mark) anchor)))
      (deactivate-mark)
      (goto-char anchor))
    (ert-info
     ("Wait for the first completed reply and spinner to clear")
     (omnigent-integration--wait
      (lambda ()
        (and (omnigent-integration--message-position first-reply)
             (eq
              (omnigent-integration--session-row-face id)
              'omnigent-default)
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
      (ert-info
       ("The completed reply keeps point inside the bold text")
       (should (looking-at "reply[*][*] gives"))
       (should
        (memq
         'markdown-bold-face
         (append
          (ensure-list (get-text-property bold-word 'face))
          (ensure-list
           (get-text-property bold-word 'font-lock-face)))))))
    (ert-info
     ("M-w copies the command without its hidden backticks")
     (should (search-forward "`pwd`" nil t))
     (push-mark (- (point) 5) t t)
     (omnigent-integration-press "M-w")
     (should (equal (car kill-ring) "pwd")))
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
     (let ((before (point))
           (start (window-start)))
       (omnigent-integration-press "C-c C-r")
       (unless (= (point) (point-max))
         (ert-fail
          (list
           "Point moved during reconnect"
           :before before
           :after (point)
           :window-start-before start
           :window-start-after (window-start)))))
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
              'omnigent-default)
             (not (omnigent-integration--session-row-spinner id))))))
    (ert-info
     ("The completed transcript removes the steering marker")
     (should-not
      (omnigent-integration--message-position "[steering] >")))
    (omnigent-integration--check-messaging-history history)
    (ert-info
     ("The transcript contains the last part of the reply only once")
     (should
      (= (how-many "before the last part of this reply arrives"
                   (point-min) (point-max))
         1)))))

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
             "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="))
           ((type . "output_text")
            (text . "After the screenshot."))]))))))))

(defun omnigent-integration--check-assistant-image ()
  "Check the image and its surrounding text in the current transcript.
Find the image between its two text parts, because rendered Markdown
may change the text between them."
  (let* ((before "Before the screenshot.")
         (after "After the screenshot.")
         (image
          (ert-info
           ("The reply renders an image between its surrounding text")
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
                       (eq
                        (car-safe
                         (get-text-property position 'display))
                        'image))
                     (number-sequence start end)))))
             (ert-test-failed
              (message "Transcript end: %S"
                       (buffer-substring-no-properties
                        (max (point-min)
                             (- (point-max) 600))
                        (point-max)))
              (signal (car err) (cdr err)))))))
    (ert-info
     ("The text appears once and the inline image is protected")
     (should
      (= (how-many (regexp-quote before) (point-min) (point-max)) 1))
     (should (get-text-property image 'read-only)))
    (let ((display (get-text-property image 'display)))
      (ert-info
       ("The inline PNG renders at a positive width")
       (should (eq (image-property display :type) 'png))
       (should (> (car (image-size display t)) 0))))))

(defconst omnigent-integration--workspace-image-png
  (base64-decode-string
   "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")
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
  (let*
      ((stream
        (buffer-local-value 'omnigent-conversation--stream buffer))
       (sse (omnigent-stream-process stream))
       (ws
        (ert-info
         ("The session updates socket is connected before disconnect")
         (omnigent-integration--wait
          (lambda ()
            (when (omnigent-session-updates-connected
                   omnigent-sessions-updates)
              (omnigent-session-updates-websocket
               omnigent-sessions-updates))))))
       callback-called)
    (ert-info
     ("The stream, updates socket and host are live before disconnect")
     (should (process-live-p sse))
     (should (websocket-openp ws))
     (should (process-live-p host)))
    (let ((request
           (omnigent-transport-get-session
            id (lambda (_status _body) (setq callback-called t)))))
      (unwind-protect
          (progn
            (ert-info
             ("The request is still pending before disconnect")
             (should (buffer-live-p request))
             (should-not callback-called))
            (omnigent-disconnect)
            (ert-info
             ("Disconnect closes the conversation and transports without calling back")
             (omnigent-integration--wait
              (lambda ()
                (and (not (buffer-live-p request))
                     (not (websocket-openp ws))
                     (not (process-live-p host)))))
             (should-not callback-called)
             (should-not (process-live-p sse))
             (should-not (buffer-live-p buffer))))
        (when (buffer-live-p request)
          (kill-buffer request))))))

(ert-deftest omnigent-integration-messaging ()
  "Send a message, jump between prompts, edit a draft and select text while the reply streams.
Keep point when Markdown appears, then copy inline code with M-w.
Queue a message, reconnect while editing, reopen the session and disconnect."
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
         "**Streaming reply** gives Emacs time to show an update while the user edits a draft and then reads the final reply. Run `pwd`.")
        (final-reply
         "Final reply starts and gives Emacs time to reconnect before the last part of this reply arrives."))
     (omnigent-integration-mock-reply
      run "Messaging fixture"
      `(((text . ,first-reply) (stream . t) (chunk_delay . 0.35))
        ((text . ,queue-reply) (stream . t) (chunk_delay . 0.35))
        ((text . ,final-reply) (stream . t) (chunk_delay . 0.35))))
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
                     (point)
                     omnigent-conversation--prompt-start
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
                   (ert-info
                    ("Reopening the conversation shows an empty composer")
                    (should (string-suffix-p "> " (buffer-string)))))
                 (omnigent-integration--check-messaging-disconnect
                  id reopened host))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(defun omnigent-integration--server-pending-texts (id)
  "Return the texts of the pending inputs that the server saved for ID."
  (mapcar
   (lambda (input)
     (let ((content (alist-get 'content input)))
       (if (stringp content)
           content
         (alist-get 'text (car content)))))
   (alist-get
    'pending_inputs
    (omnigent-integration--get-json
     (omnigent-transport--session-path id)))))

(ert-deftest omnigent-integration-messaging-saved-message ()
  "Reopen a conversation and see a message that the server saved.
Send a prompt, then send a message while the reply streams.  The server
saves the message until the agent can take it.  Close and reopen the
conversation, see the saved message as steering input, and see it move
into the transcript once on delivery."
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
        (prompt "Saved message fixture first prompt")
        (saved "Saved message fixture sent while busy")
        (first-reply
         "Saved reply starts and streams slowly so that the user can send another message, close this conversation and reopen the conversation before the last part of this reply arrives.")
        (saved-reply "Saved message reply arrives after delivery."))
     (omnigent-integration-mock-reply
      run "Saved message fixture"
      `(((text . ,first-reply) (stream . t) (chunk_delay . 0.35))
        ((text . ,saved-reply) (stream . t) (chunk_delay . 0.05))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Saved message journey"))
                    (buffer
                     (omnigent-integration--open-session-row id)))
               (with-current-buffer buffer
                 (goto-char (point-max))
                 (insert prompt)
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The first reply starts to stream")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--message-position
                      "Saved reply starts"))))
                 (goto-char (point-max))
                 (insert saved)
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The sent message shows as steering input")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (string-suffix-p "\n\n> " (buffer-string))
                          (omnigent-integration--message-position
                           (concat "[steering] > " saved)))))))
               (ert-info
                ("The server saves the message while the agent is busy")
                (should
                 (equal
                  (omnigent-integration--server-pending-texts id)
                  (list saved))))
               (kill-buffer buffer)
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (ert-info
                  ("The reopened conversation shows the saved message as steering input")
                  (let ((position
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--message-position
                             (concat "[steering] > " saved))))))
                    (should-not
                     (omnigent-integration--message-position
                      saved-reply))
                    (should (get-text-property position 'read-only))
                    (should
                     (string-suffix-p "\n\n> " (buffer-string)))))
                 (ert-info
                  ("The agent takes the saved message and replies")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-integration--message-position
                           saved-reply)
                          (eq
                           (omnigent-integration--session-row-face id)
                           'omnigent-default)))))
                 (ert-info
                  ("Delivery removes the steering marker")
                  (should-not
                   (omnigent-integration--message-position
                    "[steering] >")))
                 (omnigent-integration--check-message-history
                  (list prompt saved saved-reply))
                 (ert-info
                  ("The server has no saved message left")
                  (should-not
                   (omnigent-integration--server-pending-texts
                    id))))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(defun omnigent-integration--wait-for-chart (text)
  "Bring TEXT into view and wait for the chart to render."
  (condition-case err
      (omnigent-integration--wait
       (lambda ()
         ;; Emacs defers Markdown and image downloads offscreen.
         (when-let* ((pos
                      (omnigent-integration--message-position text))
                     (window (get-buffer-window (current-buffer))))
           (unless (pos-visible-in-window-p pos window)
             (set-window-point window pos))
           (omnigent-integration--rendered-image text))))
    (ert-test-failed
     (let ((pos (omnigent-integration--message-position text))
           (window (get-buffer-window (current-buffer)))
           (cached
            (and omnigent-conversation--images
                 (gethash
                  "chart.png" omnigent-conversation--images))))
       (message
        "Chart timeout: status %S ready %S link %S visible %S cache %S"
        omnigent-conversation--status
        (omnigent-conversation-ready-p)
        pos
        (and pos window (pos-visible-in-window-p pos window))
        (cond
         ((equal cached omnigent-integration--workspace-image-png)
          'matches)
         ((stringp cached)
          'different)
         (t
          cached)))
       (when pos
         (dolist (key
                  '(omnigent-conversation-markdown
                    omnigent-conversation-markdown-done
                    omnigent-conversation-image
                    fontified))
           (message "Chart timeout: %s %S"
                    key
                    (get-text-property pos key)))))
     (signal (car err) (cdr err)))))

(ert-deftest omnigent-integration-messaging-images ()
  "Read a reply that shows a workspace image, and open the image.
Journeys, in order:
1. Ask the agent, read its reply that links a workspace image, and see
   the image and a Mermaid diagram inline.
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
            (expand-file-name "image-workspace"
                              (omnigent-integration-run-root run))))
          (diagram "```mermaid\ngraph TD\nA-->B\n```")
          (shown "![Build chart](chart.png)")
          (missing "![Old chart](missing.png)"))
     (make-directory workspace t)
     (let ((coding-system-for-write 'no-conversion))
       (write-region omnigent-integration--workspace-image-png
                     nil
                     (expand-file-name "chart.png" workspace)
                     nil
                     'silent))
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
                 ;; Supply rendered bytes without requiring a local browser.
                 (setq-local omnigent-conversation--images
                             (make-hash-table :test #'equal))
                 (puthash
                  '(mermaid . "graph TD\nA-->B\n")
                  omnigent-integration--workspace-image-png
                  omnigent-conversation--images)
                 (omnigent-integration-mock-reply
                  run "Workspace image fixture"
                  `(((text
                      .
                      ,(concat
                        "Here is the chart:\n\n"
                        shown
                        "\n\nThe old one is gone:\n\n"
                        missing
                        "\n\n"
                        diagram))
                     (stream . t))))
                 (goto-char (point-max))
                 (insert "Workspace image fixture: show the chart")
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("See the workspace image inline in the reply")
                  (let ((image
                         (omnigent-integration--wait-for-chart
                          shown)))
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
                            (eq
                             (gethash
                              "missing.png"
                              omnigent-conversation--images)
                             'failed)))))
                  (should-not
                   (omnigent-integration--rendered-image missing)))
                 (ert-info
                  ("See the Mermaid diagram in the reply")
                  (should
                   (omnigent-integration--rendered-image diagram)))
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
                                (list
                                 omnigent-transport--generation
                                 id
                                 "chart.png")))
                             (buffer-list))))))
                    (unwind-protect
                        (with-current-buffer preview
                          (should (derived-mode-p 'image-mode))
                          (should
                           (eq
                            (window-buffer
                             (selected-window))
                            preview)))
                      (kill-buffer preview))))
                 (ert-info
                  ("Render a later image message below the reply")
                  ;; Keep the cursor in the earlier reply, where a
                  ;; reader would be, while the new message renders.
                  (goto-char
                   (omnigent-integration--message-position shown))
                  (set-window-point
                   (get-buffer-window buffer) (point))
                  (omnigent-integration--wait
                   (lambda ()
                     (and
                      (omnigent-conversation-ready-p)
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
                                  (point-min)
                                  (point-max))
                        1))
                    (should
                     (= (how-many "After the screenshot\\."
                                  (point-min)
                                  (point-max))
                        1)))))
               (kill-buffer buffer)
               (ert-info
                ("Reopen the session and see the image again")
                (with-current-buffer
                    (omnigent-integration--open-session-row id)
                  (omnigent-integration--wait-for-chart shown)))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(ert-deftest omnigent-integration-messaging-embedded-image ()
  "Read an assistant message with an embedded image.
Journeys, in order:
1. See an image embedded in an assistant message.
2. Reopen the session and see the image again."
  (omnigent-integration-with-session
   (run id "Embedded image journey")
   (ert-info
    ("See an image embedded in an assistant message")
    (omnigent-integration--wait #'omnigent-conversation-ready-p)
    (omnigent-integration--post-assistant-image id)
    (omnigent-integration--check-assistant-image))
   (kill-buffer (current-buffer))
   (ert-info
    ("Reopen the session and see the image again")
    (with-current-buffer (omnigent-integration--open-session-row id)
      (omnigent-integration--check-assistant-image)))))

(defun omnigent-integration--write-delegation-agent
    (root meta-message)
  "Write a delegation bundle with one worker and a skill using META-MESSAGE under ROOT."
  (let*
      ((bundle (expand-file-name "delegation" root))
       (worker (expand-file-name "agents/worker" bundle))
       (skill (expand-file-name "skills/fixture-context" bundle))
       (executor
        (concat
         "spec_version: 1\nexecutor:\n  type: omnigent\n"
         "  auth: {type: provider, name: test-mock}\n"
         "  config: {harness: openai-agents}\n"
         "llm: {model: mock-model}\n"
         "os_env: {type: caller_process, cwd: ., sandbox: {type: none}}\n")))
    (make-directory worker t)
    (make-directory skill t)
    (with-temp-file (expand-file-name "SKILL.md" skill)
      (insert
       "---\nname: fixture-context\ndescription: Supply test context.\n---\n"
       meta-message
       "\n"))
    (with-temp-file (expand-file-name "config.yaml" bundle)
      (insert
       executor
       "name: delegation-fixture\nprompt: Delegate work to the worker.\n"
       "tools: {agents: [worker]}\n"))
    (with-temp-file (expand-file-name "config.yaml" worker)
      (insert executor "name: worker\nprompt: Report the result.\n"))
    bundle))

(defun omnigent-integration--delegation-session (run meta-message)
  "Create a session in RUN with a worker and a skill containing META-MESSAGE.
Upload the bundle with the session so other tests retain their default agents."
  (let* ((root (omnigent-integration-run-root run))
         (default-directory
          (file-name-as-directory
           (omnigent-integration--write-delegation-agent
            root meta-message))))
    (omnigent-integration--bundle-session
     run
     default-directory
     "Delegation journey"
     "mock-model"
     '("config.yaml" "agents" "skills"))))

(defun omnigent-integration--rewind-session (run)
  "Start a Claude SDK session on RUN with the local Anthropic mock."
  (let ((directory
         (make-temp-file (expand-file-name
                          "rewind-"
                          (omnigent-integration-run-root run))
                         t)))
    (with-temp-file (expand-file-name "config.yaml" directory)
      (insert
       "spec_version: 1\nname: rewind-fixture\nprompt: Answer directly.\n"
       "executor:\n  type: omnigent\n  config: {harness: claude-sdk}\n"
       "  auth: {type: provider, name: test-claude}\n"
       "llm: {model: claude-sonnet-4-20250514}\n"
       "os_env: {type: caller_process, cwd: ., sandbox: {type: none}}\n"))
    (omnigent-integration--bundle-session
     run
     directory
     "Claude rewind"
     "claude-sonnet-4-20250514"
     '("config.yaml"))))

(defun omnigent-integration--release-delegation-gate (mock gate)
  "Wait for the named GATE on MOCK and release it."
  (let ((omnigent-server-url mock)
        (url-request-method "POST"))
    (ert-info
     ((format "The mock releases the %s gate" gate))
     (omnigent-integration--wait
      (lambda ()
        (eq
         t
         (alist-get
          'released
          (omnigent-integration--get-json
           (concat "/gate/release?gate=" gate)))))))))

(defun omnigent-integration--check-delegation-transcript
    (parent-reply meta-reply meta-message worker-reply)
  "Check visible replies and hidden work messages in the parent's transcript."
  (ert-info
   ("The transcript shows both replies and the command without exposing hidden context")
   (should (omnigent-integration--message-position parent-reply))
   (should (omnigent-integration--message-position meta-reply))
   (should
    (omnigent-integration--message-position "You:\n/fixture-context"))
   (should-not (omnigent-integration--message-position meta-message)))
  ;; The inbox can retain the worker reply and notice inside a collapsed tool block.
  (dolist (text (list worker-reply "[System: sub-agent"))
    (save-excursion
      (goto-char (point-min))
      (while (search-forward text nil t)
        (ert-info
         ("Hidden context stays invisible in the conversation")
         (should (invisible-p (match-beginning 0))))))))

(ert-deftest omnigent-integration-messaging-agent-delegation ()
  "Follow the animated spinner before the age and check both sends.
Expand and collapse the failed send, then open the worker conversation.
Read the parent's answer, run a skill, and reopen the conversation.
Check that internal notifications and skill context stay hidden."
  (let
      ((meta-message
        "Delegation fixture internal context, hidden from the transcript"))
    (omnigent-integration-with-run
     run
     (let*
         ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (mock (omnigent-integration-run-mock-url run))
          ;; The mock chooses the longest match in the conversation.
          ;; Keep the prompt shorter than the inbox notification match.
          (prompt "Delegate one fixture task")
          (child-prompt "Delegation fixture worker task")
          (worker-reply "The worker found the answer.")
          (parent-reply "The parent collected the answer.")
          (meta-reply "The parent received the context."))
       (omnigent-integration-mock-reply
        run prompt
        `(((block . t)
           (gate . "dispatch")
           (tool_calls
            .
            [((call_id . "delegation-missing")
              (name . "sys_session_send")
              (arguments
               .
               ,(json-encode
                 '((session_id . "conv_missing")
                   (args . "Report progress")))))
             ((call_id . "delegation-dispatch")
              (name . "sys_session_send")
              (arguments
               .
               ,(json-encode
                 `((agent . "worker")
                   (title . "fixture-worker")
                   (args . ,child-prompt)))))]))
          ((text . "The parent dispatched the worker.")
           (block . t)
           (gate . "delegation-wait")))
        ["sys_session_send"])
       (omnigent-integration-mock-reply
        run
        child-prompt
        `(((text . ,worker-reply) (block . t) (gate . "worker")))
        [])
       (omnigent-integration-mock-reply
        run "Call sys_read_inbox to collect."
        `(((tool_calls
            .
            [((call_id . "delegation-inbox")
              (name . "sys_read_inbox")
              (arguments . "{}"))]))
          ((text . ,parent-reply)))
        ["sys_read_inbox"])
       (omnigent-integration-mock-reply
        run
        meta-message
        `(((text . ,meta-reply)))
        ["sys_session_send"])
       (save-window-excursion
         (unwind-protect
             (condition-case err
                 (progn
                   (omnigent-connect omnigent-server-url)
                   (let* ((parent
                           (omnigent-integration--delegation-session
                            run meta-message))
                          (parent-buffer
                           (omnigent-integration--open-session-row
                            parent))
                          (children-path
                           (format "/v1/sessions/%s/child_sessions"
                                   parent))
                          child)
                     (with-current-buffer parent-buffer
                       (omnigent-integration-send parent prompt)
                       (ert-info
                        ("The parent shows a busy row and spinner")
                        (omnigent-integration--wait
                         (lambda ()
                           (and
                            (omnigent-integration--session-row-spinner
                             parent)
                            (member
                             (overlay-get
                              omnigent-conversation--busy-overlay
                              'before-string)
                             omnigent-indicator-running))))))
                     (omnigent-integration--release-delegation-gate
                      mock "dispatch")
                     (ert-info
                      ("The running child creates a collapsed branch without a refresh")
                      (setq child
                            (omnigent-integration--wait
                             (lambda ()
                               (let*
                                   ((rows
                                     (alist-get
                                      'data
                                      (omnigent-integration--get-json
                                       children-path)))
                                    (id (alist-get 'id (car rows))))
                                 (when (and
                                        id
                                        (omnigent-sessions-children
                                         parent))
                                   id))))))
                     (save-selected-window
                       (select-window
                        (get-buffer-window "*omnigent-sessions*"))
                       (goto-char
                        (omnigent-integration--session-row parent))
                       (ert-info
                        ("The collapsed delegation row hides the worker")
                        (should
                         (looking-at "  ▸ Delegation journey ⣼ "))
                        (should-not
                         (omnigent-integration--session-row child)))
                       (omnigent-integration-press "TAB")
                       (ert-info
                        ("The expanded worker row shows a spinner")
                        (should
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--session-row-spinner
                             child)))))
                       (ert-info
                        ("The worker appears directly below its parent")
                        (should
                         (= (omnigent-integration--session-row child)
                            (line-beginning-position 2)))
                        (should
                         (save-excursion
                           (forward-line 1)
                           (looking-at "      worker:"))))
                       (omnigent-integration-press "TAB")
                       (ert-info
                        ("Navigation returns point to the parent")
                        (should
                         (eq
                          (point)
                          (omnigent-integration--session-row
                           parent))))
                       (ert-info
                        ("Collapsing the parent hides its worker")
                        (should-not
                         (omnigent-integration--session-row child)))
                       (omnigent-integration-press "TAB")
                       (ert-info
                        ("Point stays on the parent after the tree changes")
                        (should
                         (eq
                          (point)
                          (omnigent-integration--session-row
                           parent))))
                       (ert-info
                        ("Expanding the parent reveals the worker again")
                        (should
                         (omnigent-integration--session-row child))))
                     (with-current-buffer parent-buffer
                       (ert-info
                        ("Find the message group in the parent transcript")
                        (omnigent-integration--wait
                         (lambda ()
                           (goto-char (point-min))
                           (search-forward "messaged 1 session"
                                           nil
                                           t)))
                        (beginning-of-line))
                       (omnigent-integration-press "C-c @ C-e")
                       (ert-info
                        ("The worker dispatch shows a check mark")
                        (omnigent-integration--wait
                         (lambda ()
                           (goto-char (point-min))
                           (and (search-forward "▶ ✓ sys_session_send"
                                                nil
                                                t)
                                (not
                                 (invisible-p
                                  (match-beginning 0)))))))
                       (ert-info
                        ("The missing session shows only a cross and hides the error")
                        (goto-char (point-min))
                        (should
                         (search-forward "Message @conv_missing"
                                         nil t))
                        (beginning-of-line)
                        (should-not (invisible-p (point)))
                        (should
                         (looking-at "▶ x Message @conv_missing$"))
                        (save-excursion
                          (should
                           (search-forward "session_not_found" nil t))
                          (should (invisible-p (match-beginning 0)))))
                       (omnigent-integration-press "C-c @ C-e")
                       (ert-info
                        ("Expanding the failed send reveals the error")
                        (omnigent-integration--wait
                         (lambda ()
                           (goto-char (point-min))
                           (search-forward "▼ x Message @conv_missing"
                                           nil
                                           t)))
                        (save-excursion
                          (should
                           (search-forward "session_not_found" nil t))
                          (should-not
                           (invisible-p (match-beginning 0))))
                        (beginning-of-line))
                       (omnigent-integration-press "C-c @ C-c")
                       (ert-info
                        ("Closing the failed send hides the error again")
                        (omnigent-integration--wait
                         (lambda ()
                           (goto-char (point-min))
                           (search-forward "▶ x Message @conv_missing"
                                           nil
                                           t)))
                        (should
                         (search-forward "session_not_found" nil t))
                        (should (invisible-p (match-beginning 0))))
                       (ert-info
                        ("The parent's spinner advances while the child is running")
                        (let
                            ((row-frame
                              (omnigent-integration--session-row-spinner
                               parent))
                             (frame
                              (overlay-get
                               omnigent-conversation--busy-overlay
                               'before-string))
                             (frames omnigent-indicator-running))
                          (should (member frame frames))
                          (omnigent-integration--wait
                           (lambda ()
                             (let
                                 ((next
                                   (overlay-get
                                    omnigent-conversation--busy-overlay
                                    'before-string)))
                               (should (member next frames))
                               ;; Upstream v0.25.0 can report the running
                               ;; child as idle for a moment, in the child
                               ;; list and in session updates, and the row
                               ;; then shows no spinner.  Require both
                               ;; spinners when the frame advances instead
                               ;; of on every poll.
                               (and
                                (omnigent-integration--session-row-spinner
                                 parent)
                                (omnigent-integration--session-row-spinner
                                 child)
                                (not (equal next frame))
                                (not
                                 (equal
                                  row-frame
                                  (omnigent-integration--session-row-spinner
                                   parent))))))))))
                     (let ((child-buffer
                            (omnigent-integration--open-session-row
                             child)))
                       (ert-info
                        ("The session list remains visible during delegation")
                        (should
                         (get-buffer-window "*omnigent-sessions*")))
                       (ert-info
                        ("Parent and worker open in different conversation buffers")
                        (should-not (eq parent-buffer child-buffer)))
                       (omnigent-integration--release-delegation-gate
                        mock "worker")
                       (with-current-buffer child-buffer
                         (ert-info
                          ("The worker shows its reply and becomes idle")
                          (omnigent-integration--wait
                           (lambda ()
                             (and
                              (omnigent-integration--message-position
                               worker-reply)
                              (eq
                               (omnigent-integration--session-row-face
                                child)
                               'omnigent-default)
                              (not
                               (omnigent-integration--session-row-spinner
                                child))))))
                         (let ((host
                                (buffer-local-value
                                 'omnigent-conversation-host-id
                                 parent-buffer)))
                           (ert-info
                            ("The worker uses the expected host")
                            (should host)
                            (should
                             (equal
                              omnigent-conversation-host-id host))))
                         (ert-info
                          ("The worker transcript excludes the parent reply")
                          (should-not
                           (omnigent-integration--message-position
                            parent-reply)))))
                     (omnigent-integration--release-delegation-gate
                      mock "delegation-wait")
                     (with-current-buffer
                         (omnigent-integration--open-session-row
                          parent)
                       (ert-info
                        ("The parent shows its own reply and returns to idle")
                        (omnigent-integration--wait
                         (lambda ()
                           (and
                            (omnigent-integration--message-position
                             parent-reply)
                            (eq
                             (omnigent-integration--session-row-face
                              parent)
                             'omnigent-default)
                            (not
                             (omnigent-integration--session-row-spinner
                              parent))
                            (equal
                             (overlay-get
                              omnigent-conversation--busy-overlay
                              'before-string)
                             " ")))))
                       (omnigent-integration-send
                        parent "/fixture-context")
                       (ert-info
                        ("Hidden context reaches the parent and the server history")
                        (omnigent-integration--wait
                         (lambda ()
                           (omnigent-integration--message-position
                            meta-reply)))
                        (let ((items
                               (alist-get
                                'data
                                (omnigent-integration--get-json
                                 (format "/v1/sessions/%s/items"
                                         parent)))))
                          (should
                           (string-search
                            "[System: sub-agent worker/fixture-worker finished (completed)"
                            (json-encode items)))
                          (should
                           (seq-some
                            (lambda (item)
                              (let ((output (alist-get 'output item)))
                                (and (stringp output)
                                     (string-search
                                      worker-reply output))))
                            items))
                          (should
                           (seq-some
                            (lambda (item)
                              (and (eq
                                    (alist-get 'is_meta item) t)
                                   (string-search
                                    meta-message (json-encode item))))
                            items))))
                       (omnigent-integration--check-delegation-transcript
                        parent-reply
                        meta-reply
                        meta-message
                        worker-reply))
                     (kill-buffer parent-buffer)
                     (with-current-buffer
                         (omnigent-integration--open-session-row
                          parent)
                       (omnigent-integration--check-delegation-transcript
                        parent-reply
                        meta-reply
                        meta-message
                        worker-reply))))
               (error
                (message "Session list:\n%s"
                         (with-current-buffer "*omnigent-sessions*"
                           (buffer-string)))
                (message "Current buffer:\n%s" (buffer-string))
                (dolist (log (omnigent-integration-run-logs run))
                  (message "%s:\n%s"
                           (buffer-name log)
                           (omnigent-integration--log-text log)))
                (signal (car err) (cdr err))))
           (omnigent-disconnect)))))))

(defun omnigent-integration--answer-request
    (session-id
     request-id title params label expected &optional fill mirror)
  "Answer a request for SESSION-ID in the current buffer.
Use REQUEST-ID as the seed for a bridge ID with 32 hex digits.
TITLE and PARAMS describe the request; PARAMS override the default form mode.  Click LABEL and compare the
verdict with EXPECTED.  Call FILL to enter answers, if supplied.
Check that MIRROR also receives and clears the request, if supplied."
  (let*
      ((request-id (concat "elicit_agy_" (md5 request-id)))
       (path (format "/v1/sessions/%s" session-id))
       (request-path (concat path "/elicitations/" request-id))
       (params (append params `((mode . "form") (message . ,title))))
       (draft-offset (- (point-max) (point)))
       result
       ;; This hook holds the request open and returns the actual verdict.
       (response
        (let ((url-request-method "POST")
              (url-request-extra-headers
               '(("Content-Type" . "application/json")))
              (url-request-data
               (json-encode
                `((elicitation_id . ,request-id)
                  (params . ,params)))))
          (url-retrieve (concat
                         omnigent-server-url
                         path
                         "/hooks/antigravity-elicitation-request")
                        (lambda (status)
                          (unwind-protect
                              (setq result
                                    (if (or (plist-get status :error)
                                            (not
                                             (eq
                                              url-http-response-status
                                              200)))
                                        (list
                                         status
                                         url-http-response-status)
                                      (goto-char
                                       url-http-end-of-headers)
                                      (json-parse-buffer
                                       :object-type 'alist)))
                            (kill-buffer (current-buffer))))
                        nil t t))))
    (unwind-protect
        (progn
          (dolist (buffer (delq nil (list (current-buffer) mirror)))
            (with-current-buffer buffer
              (ert-info
               ("The request appears in the conversation")
               (omnigent-integration--wait
                (lambda ()
                  (omnigent-integration--message-position
                   (concat "> " title)))))))
          (ert-info
           ("The pending request preserves the draft and cursor position")
           (should (= (- (point-max) (point)) draft-offset))
           (should
            (string-suffix-p
             "> Unsent release draft" (buffer-string)))
           (should
            (equal
             "pending"
             (alist-get
              'status
              (omnigent-integration--get-json request-path)))))
          (when fill
            (funcall fill))
          (let ((button
                 (seq-find
                  (lambda (widget)
                    (and (widget-get widget :response-action)
                         (equal (widget-value widget) label)))
                  omnigent-conversation--widgets)))
            (ert-info
             ("The request offers the selected action")
             (should button))
            (widget-apply button :action))
          (ert-info
           ("The server returns the submitted answer")
           (omnigent-integration--wait (lambda () result)))
          (dolist (entry expected)
            (ert-info
             ((format "The answer contains the expected value for %s"
                      (car entry)))
             (should
              (equal (alist-get (car entry) result) (cdr entry)))))
          (dolist (buffer (delq nil (list (current-buffer) mirror)))
            (with-current-buffer buffer
              (ert-info
               ("Resolving the request removes it from the conversation")
               (omnigent-integration--wait
                (lambda ()
                  (not
                   (omnigent-integration--message-position
                    title)))))))
          (ert-info
           ("The server marks the request as resolved")
           (should
            (equal
             "resolved"
             (alist-get
              'status
              (omnigent-integration--get-json request-path)))))
          (ert-info
           ("Resolving the request preserves the draft and cursor position")
           (should (= (- (point-max) (point)) draft-offset))
           (should
            (string-suffix-p
             "> Unsent release draft" (buffer-string)))))
      ;; Kill a still-open hook request without a prompt hiding the failure.
      (when (buffer-live-p response)
        (let ((kill-buffer-query-functions nil))
          (kill-buffer response))))))

(defun omnigent-integration--elicitation-field (name)
  "Return the request field widget named NAME."
  (let ((field
         (seq-find
          (lambda (widget)
            (equal (widget-get widget :field-name) name))
          omnigent-conversation--widgets)))
    (ert-info
     ("The request form contains the requested field") (should field))
    field))

(ert-deftest omnigent-integration-messaging-elicitation-direct ()
  "Approve and decline requests, then submit forms without losing the draft.
Submit a text field, then pick one dropdown and leave another unanswered."
  (omnigent-integration-with-session
   (run id "Direct requests")
   (let ((approval '((policy_name . "integration_approval"))))
     (goto-char (point-max))
     (insert "Unsent release draft")
     (backward-char 5)
     (ert-info
      ("Accept and decline standard requests")
      (omnigent-integration--answer-request
       id
       "elicit_integration_accept"
       "Prepare the release?"
       approval
       "Approve"
       '((action . "accept")))
      (omnigent-integration--answer-request
       id
       "elicit_integration_decline"
       "Publish the draft?"
       approval
       "Decline"
       '((action . "decline"))))
     (ert-info
      ("Inspect a whole native call and its grants before approving")
      (let ((command (concat "echo " (make-string 2000 ?x))))
        (omnigent-integration--answer-request
         id
         "elicit_integration_whole_call"
         "Run the long build?"
         `(,@approval
           (content_preview . "Bash({\"command\": \"echo xx")
           (tool_input
            .
            ((command . ,command)
             (networkApprovalContext
              . ((host . "pypi.org") (protocol . "https")))
             (environmentId . "env_1"))))
         "Approve"
         '((action . "accept"))
         (lambda ()
           (let ((text
                  (buffer-substring-no-properties
                   omnigent-conversation--request-start
                   omnigent-conversation--pending-start)))
             (ert-info
              ("The whole command appears, not the cut preview")
              (should
               (string-search (concat "\n" command "\n") text)))
             (ert-info
              ("The requested grants appear")
              (should
               (string-search
                (concat
                 "Grants requested:\n\n"
                 "- Network host: `https://pypi.org`\n"
                 "- Environment: `env_1`")
                text))))))))
     (ert-info
      ("Submit a schema answer")
      (omnigent-integration--answer-request
       id
       "elicit_integration_schema"
       "Which branch should I use?"
       '((requestedSchema
          .
          ((type . "object")
           (required . ["branch"])
           (properties
            .
            ((branch
              .
              ((type . "string") (title . "Release branch"))))))))
       "Submit"
       '((action . "accept") (content . ((branch . "release/2.4"))))
       (lambda ()
         (save-excursion
           (goto-char
            (widget-field-start
             (omnigent-integration--elicitation-field "branch")))
           (insert "release/2.4")))))
     (ert-info
      ("Pick from a dropdown and leave a dropdown unanswered")
      (omnigent-integration--answer-request
       id
       "elicit_integration_dropdown"
       "How should I ship it?"
       '((requestedSchema
          .
          ((type . "object")
           (properties
            .
            ((channel
              .
              ((type . "string")
               (title . "Channel")
               (enum . ["beta" "stable"])))
             (notify
              . ((type . "boolean") (title . "Notify users"))))))))
       "Submit"
       '((action . "accept") (content . ((channel . "stable"))))
       (lambda ()
         (let ((channel
                (omnigent-integration--elicitation-field "channel"))
               (notify
                (omnigent-integration--elicitation-field "notify")))
           (ert-info
            ("Untouched dropdowns start as Unanswered")
            (should (eq (widget-value channel) :unanswered))
            (should (eq (widget-value notify) :unanswered)))
           (widget-value-set channel "stable")
           (widget-apply channel :notify channel)))))
     (ert-info
      ("Pick titled choices, several regions and an explicit empty value")
      (omnigent-integration--answer-request
       id
       "elicit_integration_titled"
       "Where should I deploy?"
       '((requestedSchema
          .
          ((type . "object")
           (required . ["env" "regions"])
           (properties
            .
            ((env
              .
              ((type . "string")
               (title . "Environment")
               (oneOf
                .
                [((const . "prod") (title . "Production"))
                 ((const . "") (title . "No environment"))])))
             (regions
              .
              ((type . "array")
               (title . "Regions")
               (items
                .
                ((anyOf
                  .
                  [((const . "us") (title . "United States"))
                   ((const . "eu") (title . "Europe"))]))))))))))
       "Submit"
       '((action . "accept")
         (content . ((env . "") (regions . ["us" "eu"]))))
       (lambda ()
         (let ((env
                (omnigent-integration--elicitation-field "env"))
               (regions
                (omnigent-integration--elicitation-field "regions")))
           (widget-value-set env "")
           (widget-apply env :notify env)
           (ert-info
            ("The form shows choice titles instead of raw values")
            (should
             (omnigent-integration--message-position
              "No environment"))
            (should
             (omnigent-integration--message-position
              "United States")))
           (widget-value-set regions '("us" "eu"))
           (widget-apply regions :notify regions)))))
     (ert-info
      ("Allow and decline Claude MCP link requests in the buffer")
      (dolist (entry
               '(("Allow link" . "accept") ("Decline" . "decline")))
        (omnigent-integration--answer-request
         id
         (concat "elicit_integration_link_" (cdr entry))
         "Authorize the docs server?"
         '((mode . "url")
           (policy_name . "claude_native_mcp_elicitation")
           (url . "https://example.com/authorize"))
         (car entry)
         `((action . ,(cdr entry)))))))))

(ert-deftest omnigent-integration-messaging-elicitation-mirrored ()
  "Answer a child approval from the parent, then a question from the child.
Check that both conversations clear the requests and retain their drafts."
  (omnigent-integration-with-session
   (run id "Mirrored requests")
   (let ((parent (current-buffer))
         child-id
         child)
     (omnigent-transport-request
      "POST" "/v1/sessions"
      (lambda (status body)
        (ert-info
         ("The server accepts the child session request")
         (should (omnigent-transport-success-p status)))
        (setq child-id (alist-get 'id body)))
      `((agent_id
         .
         ,(alist-get
           'id
           (seq-find
            (lambda (agent)
              (equal (alist-get 'name agent) "codex-native-ui"))
            (alist-get
             'data (omnigent-integration--get-json "/v1/agents")))))
        (parent_session_id . ,id) (title . "Elicitation child")))
     (ert-info
      ("The child session receives an ID")
      (omnigent-integration--wait (lambda () child-id)))
     (omnigent-conversation-open child-id)
     (setq child (omnigent-sessions-buffer child-id))
     (with-current-buffer child
       (ert-info
        ("The child conversation is ready for a draft")
        (omnigent-integration--wait #'omnigent-conversation-ready-p))
       (goto-char (point-max))
       (insert "Unsent release draft"))
     (with-current-buffer parent
       (goto-char (point-max))
       (insert "Unsent release draft")
       (backward-char 5)
       (ert-info
        ("Choose a persistence scope from the parent")
        (omnigent-integration--answer-request
         child-id
         "elicit_integration_persist"
         "Allow the release tool?"
         '((policy_name . "codex_native_mcp_elicitation")
           (_meta
            .
            ((codex_approval_kind . "mcp_tool_call")
             (persist . ["session" "always"]))))
         "Always allow"
         '((action . "accept") (_meta . ((persist . "always"))))
         (lambda ()
           (should
            (member
             "Approve for this session"
             (mapcar #'widget-value omnigent-conversation--widgets))))
         child)))
     (with-current-buffer child
       (ert-info
        ("Select an option and enter a custom answer from the child")
        (omnigent-integration--answer-request
         child-id
         "elicit_integration_question"
         "Plan the release"
         '((policy_name . "codex_native_request_user_input")
           (ask_user_question
            .
            ((questions
              .
              [((id . "branch")
                (question . "Pick a branch")
                (isOther . :json-false)
                (options . [((label . "main")) ((label . "stable"))]))
               ((id . "notes")
                (question . "Which notes?")
                (isOther . t)
                (options . [((label . "Default notes"))]))]))))
         "Submit"
         '((action . "accept")
           (content . ((branch . "stable") (notes . "Custom notes"))))
         (lambda ()
           (let ((branch
                  (omnigent-integration--elicitation-field "branch"))
                 (notes
                  (omnigent-integration--elicitation-field "notes")))
             (ert-info
              ("The radio question has no Unanswered button and starts unselected")
              (should (= 2 (length (widget-get branch :buttons))))
              (should-not (widget-value branch)))
             (widget-apply
              (nth 1 (widget-get branch :buttons))
              :action)
             (widget-apply
              (car (last (widget-get notes :buttons)))
              :action)
             (save-excursion
               (goto-char
                (widget-field-start
                 (car (last (widget-get notes :children)))))
               (insert "Custom notes"))))
         parent))))))

(defun omnigent-integration--command-history (run id reply)
  "Send a prompt in session ID on RUN and wait for REPLY."
  (let ((prompt (concat "Prepare history for " id)))
    (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
    (omnigent-integration-send id prompt)
    (ert-info
     ("The source conversation contains a completed turn before the command")
     (omnigent-integration--wait
      (lambda ()
        (and (equal omnigent-conversation--status "idle")
             (omnigent-integration--message-position reply)))))))

(ert-deftest omnigent-integration-messaging-paste ()
  "Paste text, reject multiple files, then paste and send an image with the draft."
  (omnigent-integration-with-session
   (run id "Clipboard paste")
   (let ((select-enable-clipboard t)
         (kill-ring nil)
         (kill-ring-yank-pointer nil)
         (prompt "Describe this pasted image")
         (reply "I received the pasted image.")
         (targets [])
         attachment)
     (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
     (goto-char (point-max))
     ;; Supply clipboard data without replacing the user's system clipboard.
     (let ((interprogram-paste-function (lambda () prompt)))
       (cl-letf
           (((symbol-function 'gui-get-selection)
             (lambda (selection target)
               (when (eq selection 'CLIPBOARD)
                 (pcase target
                   ('TARGETS targets)
                   ('text/uri-list
                    "file:///one.png\r\nfile:///two.png\r\n")
                   ('image/png
                    omnigent-integration--workspace-image-png))))))
         (omnigent-integration-press "C-y")
         (ert-info
          ("C-y yanks plain text into the empty composer")
          (should
           (equal
            (buffer-substring-no-properties
             omnigent-conversation--prompt-start (point-max))
            prompt)))
         (setq targets [text/uri-list image/png])
         (ert-info
          ("C-y rejects multiple files without replacing the draft")
          (should-error
           (omnigent-integration-press "C-y")
           :type 'user-error)
          (should
           (equal
            (buffer-substring-no-properties
             omnigent-conversation--prompt-start (point-max))
            prompt)))
         (setq targets [image/png])
         (omnigent-integration-press "C-y")))
     (ert-info
      ("Pasting a PNG keeps the text and attaches the uploaded image")
      (setq attachment
            (omnigent-integration--wait
             (lambda ()
               (when-let* ((pos
                            (text-property-not-all
                             omnigent-conversation--prompt-start
                             (point-max)
                             'omnigent-attachment-path
                             nil)))
                 (get-text-property pos 'omnigent-attachment-path)))))
      (should (equal (alist-get 'type attachment) "input_image"))
      (should
       (string-suffix-p ".png" (alist-get 'filename attachment)))
      (should (stringp (alist-get 'file_id attachment)))
      (should
       (string-prefix-p
        prompt
        (buffer-substring-no-properties
         omnigent-conversation--prompt-start (point-max)))))
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The agent replies and the server stores the text and image together")
      (omnigent-integration--wait
       (lambda () (omnigent-integration--message-position reply)))
      (should
       (seq-some
        (lambda (item)
          (let ((content (json-encode (alist-get 'content item))))
            (and (string-search prompt content)
                 (string-search
                  (alist-get 'file_id attachment) content))))
        (alist-get
         'data
         (omnigent-integration--get-json
          (format "/v1/sessions/%s/items" id)))))))))

(ert-deftest omnigent-integration-messaging-upload ()
  "Upload a local image, check the draft and send the attachment."
  (omnigent-integration-with-session
   (run id "Upload a file")
   (let* ((name "draft-upload.png")
          (file
           (expand-file-name name
                             (omnigent-integration-run-root run)))
          (prompt "Review my uploaded diagram")
          (reply "Diagram received.")
          attachment)
     (let ((coding-system-for-write 'no-conversion))
       (write-region
        omnigent-integration--workspace-image-png nil file
        nil 'silent))
     (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
     (omnigent-integration-compose id prompt)
     (omnigent-integration-answering
      `(("^Upload file: " . ,file))
      (omnigent-integration-run-command
       #'omnigent-conversation-upload-file))
     (ert-info
      ("Uploading preserves the draft and attaches the server image ID")
      (setq attachment
            (omnigent-integration--wait
             (lambda ()
               (when-let* ((pos
                            (omnigent-integration--message-position
                             name)))
                 (get-text-property pos 'omnigent-attachment-path)))))
      (should (equal (alist-get 'type attachment) "input_image"))
      (should (stringp (alist-get 'file_id attachment)))
      (should (omnigent-integration--message-position prompt)))
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The agent replies and the server records the uploaded image")
      (omnigent-integration--wait
       (lambda () (omnigent-integration--message-position reply)))
      (should
       (string-search
        (alist-get 'file_id attachment)
        (json-encode
         (omnigent-integration--get-json
          (format "/v1/sessions/%s/items" id)))))))))

(ert-deftest omnigent-integration-messaging-mention ()
  "Complete a session mention, send it and open the mentioned conversation."
  (omnigent-integration-with-session
   (run id "Mention source")
   (let* ((title "MentionTargetUnique")
          (target (omnigent-integration--mock-session run title))
          (prompt "Review the related session")
          (reply "Reference received.")
          (marker
           (format "[Session: \"%s\" id=%s subagent=no]"
                   title
                   target)))
     (ert-info
      ("The target is available for session completion")
      (omnigent-integration--wait
       (lambda () (omnigent-integration--session-row target))))
     (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
     (omnigent-integration-compose
      id (concat prompt " @MentionTarget"))
     (omnigent-integration-run-command #'completion-at-point)
     (ert-info
      ("Completion inserts a button for the selected session")
      (let ((pos (omnigent-integration--message-position marker)))
        (should pos)
        (should
         (equal
          (get-text-property
           pos 'omnigent-session-mention)
          (cons target title)))))
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The server stores the mention and the reply follows it")
      (omnigent-integration--wait
       (lambda () (omnigent-integration--message-position reply)))
      (should
       (string-search
        (concat "id=" target " subagent=no")
        (json-encode
         (omnigent-integration--get-json
          (format "/v1/sessions/%s/items" id)))))
      (goto-char (point-min))
      (should (search-forward marker nil t))
      (goto-char (match-beginning 0))
      (should (button-at (point))))
     (omnigent-integration-run-command #'push-button)
     (ert-info
      ("Following the mention opens the target session")
      (omnigent-integration--wait
       (lambda ()
         (when-let* ((buffer (omnigent-sessions-buffer target)))
           (get-buffer-window buffer))))))))

(ert-deftest omnigent-integration-messaging-goal ()
  "Reject an empty objective, set a goal, expand it and inspect the saved goal."
  (omnigent-integration-with-session
   (run id "Conversation goal")
   (omnigent-integration--command-history run id "Ready for a goal.")
   (let ((objective "Check the release notes"))
     (omnigent-integration-compose id "/goal")
     (omnigent-integration-answering
      '(("^Goal: " . "Set objective") ("^Goal objective: " . " "))
      (ert-info
       ("An empty objective leaves the command available for correction")
       (should-error
        (omnigent-integration-press "C-c C-c")
        :type 'user-error)
       (should
        (equal
         (buffer-substring-no-properties
          omnigent-conversation--prompt-start (point-max))
         "/goal"))))
     (omnigent-integration-answering
      `(("^Goal: " . "Set objective")
        ("^Goal objective: " . ,objective))
      (omnigent-integration-press "C-c C-c"))
     (ert-info
      ("The server stores the objective and the goal folds above the composer")
      (omnigent-integration--wait
       (lambda ()
         (equal
          (alist-get 'objective omnigent-conversation--goal)
          objective)))
      (let ((goal
             (alist-get
              'goal
              (omnigent-integration--get-json
               (format "/v1/sessions/%s/codex_goal" id)))))
        (should (equal (alist-get 'objective goal) objective))
        (should-not
         (string-search "Goal:" omnigent-conversation-header-text))
        (goto-char omnigent-conversation--pending-start)
        (should
         (search-forward (concat "▶ Goal: " (alist-get 'status goal))
                         omnigent-conversation--composer-label
                         t))
        (beginning-of-line)
        (should (invisible-p (line-end-position))))
      (should (= omnigent-conversation--prompt-start (point-max))))
     (omnigent-integration-press "C-c @ C-e")
     (ert-info
      ("Opening the goal shows its objective")
      (should (looking-at "▼ Goal: "))
      (forward-line 1)
      (should-not (invisible-p (point)))
      (should (looking-at (regexp-quote objective))))
     (omnigent-integration-press "C-c @ C-c")
     (ert-info
      ("Closing the goal hides its objective")
      (goto-char omnigent-conversation--pending-start)
      (should
       (search-forward "▶ Goal: "
                       omnigent-conversation--composer-label t))
      (should (invisible-p (line-end-position))))
     (goto-char (point-max))
     (omnigent-integration-answering
      '(("^Goal: " . "Inspect"))
      (omnigent-integration-send id "/goal"))
     (ert-info
      ("Inspecting the goal clears the command and keeps the objective")
      (omnigent-integration--wait
       (lambda ()
         (= omnigent-conversation--prompt-start (point-max))))
      (should
       (equal
        (alist-get
         'objective omnigent-conversation--goal)
        objective))))))

(ert-deftest omnigent-integration-messaging-child-file ()
  "Follow a reply link into a nested agent workspace and read the linked line."
  (omnigent-integration-with-run
   run
   (let*
       ((omnigent-server-url
         (omnigent-integration-run-server-url run))
        (omnigent-auth-token-function nil)
        (omnigent-open-session-list-on-connect t)
        ;; The server matches literal workspace prefixes. Resolve the
        ;; macOS /tmp alias before creating either workspace or its link.
        (root (file-truename (omnigent-integration-run-root run)))
        (parent (make-temp-file (expand-file-name "parent-" root) t))
        (child (make-temp-file (expand-file-name "child-" root) t))
        (file (expand-file-name "report.txt" child))
        (prompt "Link the worker output for review")
        (reply (format "[Child report](%s:2)" file))
        preview)
     (with-temp-file file
       (insert "Report\nChild workspace result\n"))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Report parent" nil parent))
                    (source
                     (omnigent-integration--get-json
                      (format "/v1/sessions/%s" id)))
                    created)
               (omnigent-transport-request
                "POST" "/v1/sessions"
                (lambda (status body)
                  (ert-info
                   ("The server accepts the child workspace")
                   (should (omnigent-transport-success-p status)))
                  (setq created body))
                `((agent_id . ,(alist-get 'agent_id source))
                  (host_id . ,(alist-get 'host_id source))
                  (sibling_source_id . ,id)
                  (workspace . ,child)
                  (model_override . "mock-model")
                  (title . "Report child")))
               (ert-info
                ("The child has its own workspace on the parent host")
                (omnigent-integration--wait (lambda () created))
                (should
                 (equal
                  (directory-file-name
                   (alist-get 'workspace created))
                  child))
                (should
                 (equal
                  (alist-get 'host_id created)
                  (alist-get 'host_id source))))
               ;; Family reads require a nested agent, not an execution child.
               (let*
                   ((child-id (alist-get 'id created))
                    (members
                     (alist-get
                      'data
                      (omnigent-integration--get-json
                       "/v1/sessions?visibility=all&limit=100&expand_families=true")))
                    (member
                     (seq-find
                      (lambda (row)
                        (equal child-id (alist-get 'id row)))
                      members)))
                 (ert-info
                  ("The reporting session represents the nested agent's family")
                  (should
                   (equal
                    (alist-get
                     'representative_id (alist-get 'family member))
                    id)))
                 (with-current-buffer (omnigent-conversation-open
                                       child-id)
                   (omnigent-integration--command-history
                    run child-id "Report ready.")))
               (omnigent-integration-mock-reply
                run prompt `(((text . ,reply))))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (omnigent-integration-send id prompt)
                 (ert-info
                  ("The parent reply contains a link to the child report")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (equal omnigent-conversation--status "idle")
                          (omnigent-integration--message-position
                           reply))))
                  (goto-char (point-min))
                  (should (search-forward "Child report" nil t))
                  (backward-char)
                  (font-lock-ensure)
                  (ert-info
                   ((format "Rendered parent reply: %s"
                            (buffer-substring-no-properties
                             (line-beginning-position)
                             (line-end-position))))
                   (should
                    (equal (markdown-link-url) (concat file ":2")))
                   (should
                    (eq
                     (key-binding (kbd "RET"))
                     #'omnigent-conversation-follow-link))))
                 (omnigent-integration-press "RET")
                 (ert-info
                  ("The family file opens read-only at the linked line")
                  (setq preview
                        (omnigent-integration--wait
                         (lambda ()
                           (seq-find
                            (lambda (b)
                              (equal
                               (buffer-local-value
                                'omnigent--workspace-file-source b)
                               (list
                                omnigent-transport--generation
                                id
                                file)))
                            (buffer-list)))))
                  (with-current-buffer preview
                    (should-not buffer-read-only)
                    (should (= (line-number-at-pos) 2))
                    (should
                     (looking-at "Child workspace result")))))))
         (when (buffer-live-p preview)
           (kill-buffer preview))
         (omnigent-disconnect))))))

(defun omnigent-integration--follow-reply-link (label)
  "Move point to the reply link LABEL and follow it with RET.
Search for the opening bracket so that LABEL in the prompt does not match."
  (goto-char (point-min))
  (ert-info
   ((format "The reply shows the link %s" label))
   (should (search-forward (concat "[" label) nil t)))
  (backward-char)
  (font-lock-ensure)
  (ert-info
   ("RET follows the link at point")
   (should
    (eq
     (key-binding (kbd "RET")) #'omnigent-conversation-follow-link)))
  (omnigent-integration-press "RET"))

(ert-deftest omnigent-integration-messaging-linked-file ()
  "Open a workspace file from a reply link, then follow a link to a missing file."
  (omnigent-integration-with-session
   (run id "Linked file")
   (let* ((root (file-truename (omnigent-integration-run-root run)))
          (directory
           (make-temp-file (expand-file-name "notes-" root) t))
          (relative
           (file-relative-name (expand-file-name "plan.md" directory)
                               root))
          (missing
           (file-relative-name (expand-file-name "absent.md"
                                                 directory)
                               root))
          (prompt "Point me to the plan and the missing notes")
          (reply
           (format "See [the plan](%s:3) and [the notes](%s)."
                   relative
                   missing))
          preview)
     (with-temp-file (expand-file-name "plan.md" directory)
       (insert "# Plan\n\nShip the linked file journey\n"))
     (unwind-protect
         (progn
           (omnigent-integration-mock-reply
            run prompt `(((text . ,reply))))
           (omnigent-integration-send id prompt)
           (ert-info
            ("The reply with both links arrives")
            (omnigent-integration--wait
             (lambda ()
               (and (equal omnigent-conversation--status "idle")
                    (omnigent-integration--message-position reply)))))
           (omnigent-integration--follow-reply-link "the plan")
           (ert-info
            ("The linked file opens as an editable copy at the linked line")
            (setq preview
                  (omnigent-integration--wait
                   (lambda ()
                     (seq-find
                      (lambda (b)
                        (equal
                         (buffer-local-value
                          'omnigent--workspace-file-source b)
                         (list
                          omnigent-transport--generation
                          id
                          relative)))
                      (buffer-list)))))
            (with-current-buffer preview
              (should-not buffer-read-only)
              (should (= (line-number-at-pos) 3))
              (should (looking-at "Ship the linked file journey"))))
           (let ((start
                  (with-current-buffer (messages-buffer)
                    (copy-marker (point-max)))))
             (omnigent-integration--follow-reply-link "the notes")
             (ert-info
              ("A link to a missing file reports the failure")
              (omnigent-integration--wait
               (lambda ()
                 (with-current-buffer (messages-buffer)
                   (save-excursion
                     (goto-char start)
                     (search-forward "Open workspace file" nil t)))))
              (should-not
               (seq-find
                (lambda (b)
                  (equal
                   (buffer-local-value
                    'omnigent--workspace-file-source b)
                   (list omnigent-transport--generation id missing)))
                (buffer-list))))))
       (when (buffer-live-p preview)
         (kill-buffer preview))
       (delete-directory directory t)))))

(ert-deftest omnigent-integration-messaging-table ()
  "Read an agent reply with a table that contains symbol glyphs.
Journeys, in order:
1. See aligned rows with alternating backgrounds."
  (omnigent-integration-with-session
   (run id "Table journey")
   (let
       ((prompt "Show device access as a table")
        (reply
         (concat
          "| Device | Shell | Web |\n| --- | --- | --- |\n"
          "| Laptop | \u2713 | \u2713 |\n| Phone | \u2717 | \u2713 |\n"
          "| Unknown device | \u2717 | \u2717 |\n")))
     (omnigent-integration-mock-reply run prompt `(((text . ,reply))))
     (omnigent-integration-send id prompt)
     (ert-info
      ("The reply arrives and its table is aligned")
      (omnigent-integration--wait
       (lambda ()
         (redisplay)
         (and (equal omnigent-conversation--status "idle")
              (let ((start
                     (omnigent-integration--message-position
                      "| Device")))
                (and start (get-text-property start 'display))))))
      (let ((window (get-buffer-window (current-buffer) t))
            widths)
        (should window)
        (save-excursion
          (goto-char
           (omnigent-integration--message-position "| Device"))
          (dotimes (row 5)
            (when (>= row 2)
              (should
               (eq
                (equal
                 (car-safe (get-text-property (point) 'face))
                 (list :background (face-background 'default nil t)))
                (cl-evenp row))))
            (push (car
                   (window-text-pixel-size
                    window
                    (line-beginning-position)
                    (line-end-position)))
                  widths)
            (forward-line 1)))
        (ert-info
         ((format "Rows %S, column %S, glyphs %S"
                  (reverse widths) (frame-char-width)
                  (mapcar
                   (lambda (glyph)
                     (save-excursion
                       (goto-char (point-min))
                       (search-forward glyph)
                       (list
                        glyph
                        (string-pixel-width glyph)
                        (let ((inhibit-read-only t))
                          (string-pixel-width
                           (buffer-substring (1- (point)) (point))))
                        (get-text-property (1- (point)) 'face)
                        (get-text-property (1- (point)) 'display)
                        (font-at (1- (point)) window))))
                   '("\u2713" "\u2717"))))
         (should
          (= (length (delete-dups (copy-sequence widths))) 1))))))))

(ert-deftest omnigent-integration-messaging-new ()
  "Start a new conversation in the same workspace with /new."
  (omnigent-integration-with-session
   (run id "Conversation /new")
   (omnigent-integration--command-history
    run id "History before /new.")
   (let* ((source
           (omnigent-integration--get-json
            (omnigent-transport--session-path id)))
          (omnigent-session-default-agent
           (alist-get 'agent_id source))
          created
          (omnigent-sessions-open-hook
           (list (lambda (session) (setq created session)))))
     (omnigent-integration-send id "/new")
     (ert-info
      ("/new opens a separate session in the same workspace and clears the prompt")
      (omnigent-integration--wait (lambda () created))
      (should-not (equal id (alist-get 'id created)))
      (should
       (equal
        (alist-get 'workspace source) (alist-get 'workspace created)))
      (should (string-suffix-p "> " (buffer-string)))))))

(ert-deftest omnigent-integration-messaging-rewind ()
  "Cancel /rewind, archive the original tree, edit the restored prompt and resend."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (first "List the topics")
         (second "Draft the original introduction")
         (edited "Write a shorter introduction for the final report")
         (reply "Here is the revised introduction."))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id (omnigent-integration--rewind-session run))
                    (source (omnigent-conversation-open id))
                    (window (selected-window))
                    replacement)
               (with-current-buffer source
                 (dolist (turn
                          (list
                           (cons first "These are the topics.")
                           (cons
                            second
                            "Here is the original introduction.")))
                   ;; Claude can also send the prompt in background requests.
                   (omnigent-integration-mock-reply
                    run
                    (car turn)
                    (make-list 5 `((text . ,(cdr turn)) (stream . t)))
                    [])
                   (omnigent-integration-send id (car turn))
                   (ert-info
                    ((format "Claude finishes the turn for %S"
                             (car turn)))
                    (condition-case err
                        (omnigent-integration--wait
                         (lambda ()
                           (and
                            (equal
                             omnigent-conversation--status "idle")
                            (omnigent-integration--message-position
                             (cdr turn)))))
                      (error
                       (message "Claude status %S, transcript %s"
                                omnigent-conversation--status
                                (buffer-substring-no-properties
                                 (point-min) (point-max)))
                       (message "Claude host log %s"
                                (omnigent-integration--log-text
                                 (car
                                  (omnigent-integration-run-logs
                                   run))))
                       (signal (car err) (cdr err))))))
                 (omnigent-integration-compose id "/rewind")
                 (dolist (cancel '(t nil))
                   (let (asked)
                     (omnigent-integration-answering
                      `(("^Rewind to prompt: " .
                         ,(lambda (_prompt choices)
                            (setq asked t)
                            (ert-info
                             ("The picker offers both user prompts newest first")
                             (should
                              (equal
                               (mapcar #'car choices)
                               (list
                                (concat "1. " second)
                                (concat "2. " first)))))
                            (if cancel
                                (signal 'quit nil)
                              (caar choices)))))
                      (omnigent-integration-press "C-c C-c")
                      (ert-info
                       ((if cancel
                            "Cancel the rewind picker"
                          "Choose the second prompt"))
                       (omnigent-integration--wait
                        (lambda () asked))))
                     (when cancel
                       (ert-info
                        ("Cancellation keeps the original session, draft and history")
                        (should (eq (window-buffer window) source))
                        (should (omnigent-conversation-ready-p))
                        (should
                         (equal
                          (omnigent-integration--composer-text)
                          "/rewind"))
                        (should
                         (omnigent-integration--message-position
                          second)))))))
               (ert-info
                ("Rewind replaces the original conversation and closes its buffer")
                (omnigent-integration--wait
                 (lambda ()
                   (and (not (buffer-live-p source))
                        (window-live-p window)
                        (setq replacement (window-buffer window))))))
               (ert-info
                ("Rewind archives the original with a searchable title")
                (should-not (omnigent-sessions-row id))
                (let ((original
                       (omnigent-integration--get-json
                        (omnigent-transport--session-path id))))
                  (should (eq (alist-get 'archived original) t))
                  (should
                   (string-prefix-p
                    "[rewined]" (alist-get 'title original)))))
               (with-current-buffer replacement
                 (let ((target omnigent-conversation-session-id))
                   (ert-info
                    ("The replacement retains the first turn and restores only the second prompt as a draft")
                    (should target)
                    (should-not (equal target id))
                    (omnigent-integration--wait
                     (lambda ()
                       (and (omnigent-conversation-ready-p)
                            (omnigent-integration--message-position
                             "These are the topics."))))
                    (should
                     (equal
                      (omnigent-integration--composer-text) second))
                    (let ((items
                           (json-encode
                            (omnigent-integration--get-json
                             (format "/v1/sessions/%s/items"
                                     target)))))
                      (should (string-search first items))
                      (should-not (string-search second items))))
                   (delete-region
                    omnigent-conversation--prompt-start (point-max))
                   (goto-char (point-max))
                   (insert edited)
                   (omnigent-integration-mock-reply
                    run
                    edited
                    (make-list 5 `((text . ,reply) (stream . t)))
                    [])
                   (omnigent-integration-press "C-c C-c")
                   (ert-info
                    ("Claude answers the edited prompt in the replacement session")
                    (omnigent-integration--wait
                     (lambda ()
                       (omnigent-integration--message-position
                        reply)))
                    (should
                     (string-search
                      edited
                      (json-encode
                       (omnigent-integration--get-json
                        (format "/v1/sessions/%s/items"
                                target))))))))))
         (omnigent-disconnect))))))

(ert-deftest omnigent-integration-messaging-compact ()
  "Run /compact and check that the result uses the success face."
  (omnigent-integration-with-session
   (run id "Conversation /compact")
   (omnigent-integration--command-history
    run id "History before /compact.")
   (let (completed)
     (add-hook 'omnigent-conversation-event-hook
               (lambda (name _data)
                 (when (equal name "response.compaction.completed")
                   (setq completed t)))
               nil t)
     (omnigent-integration-send id "/compact")
     (ert-info
      ("/compact clears the composer")
      (omnigent-integration--wait
       (lambda () (string-suffix-p "> " (buffer-string)))))
     (ert-info
      ("The server reports completed compaction and the conversation returns to idle")
      (omnigent-integration--wait
       (lambda ()
         (and completed
              (equal omnigent-conversation--status "idle")))))
     (ert-info
      ("The transcript shows one done compaction block with the success face")
      (omnigent-integration--wait
       (lambda ()
         (let ((text
                (buffer-substring-no-properties
                 (point-min) omnigent-conversation--request-start)))
           (when-let* ((start
                        (string-search
                         "✓ Conversation compacted\n" text)))
             (and (eq
                   (get-text-property (+ (point-min) start) 'face)
                   'omnigent-shadow)
                  (not (string-search "Compacting conversation" text))
                  (not
                   (string-search
                    "Compacting conversation"
                    (buffer-substring-no-properties
                     omnigent-conversation--pending-start
                     omnigent-conversation--composer-label)))
                  (= (how-many "Conversation compacted"
                               (point-min)
                               omnigent-conversation--request-start)
                     1)))))))
     (ert-info
      ("The server stores a compaction item")
      (should
       (seq-some
        (lambda (item) (equal (alist-get 'type item) "compaction"))
        (alist-get
         'data
         (omnigent-integration--get-json
          (format "/v1/sessions/%s/items" id)))))))))

(defun omnigent-integration--log-clear-failure (window events)
  "Log the state after /clear did not open a new session in WINDOW.
EVENTS lists the session events of the source conversation as
\(TIME NAME DATA)."
  (message "/clear failure: window live %S showing %S"
           (window-live-p window)
           (and (window-live-p window)
                (buffer-name (window-buffer window))))
  (dolist (event
           (seq-remove
            (lambda (event)
              (equal (nth 1 event) "session.heartbeat"))
            events))
    (message "/clear failure: event %.3f %s %S"
             (nth 0 event)
             (nth 1 event)
             (nth 2 event)))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'omnigent-conversation-mode)
        (message
         "/clear failure: %s id %s ready %S loading %S connected %S invalid %S status %S"
         (buffer-name)
         omnigent-conversation-session-id
         (omnigent-conversation-ready-p)
         omnigent-conversation--loading
         omnigent-conversation--connected
         omnigent-conversation--invalid
         omnigent-conversation--status)))))

(ert-deftest omnigent-integration-messaging-clear ()
  "Use /clear to replace a conversation and leave its history behind."
  (omnigent-integration-with-session
   (run id "Conversation /clear")
   (let ((reply "History before /clear."))
     (omnigent-integration--command-history run id reply)
     (let ((window (get-buffer-window (current-buffer)))
           (events nil))
       ;; /clear fails now and then on macOS; record what the client saw.
       (add-hook 'omnigent-conversation-event-hook
                 (lambda (name data)
                   (when (string-prefix-p "session." name)
                     (push (list (float-time) name data) events)))
                 nil t)
       (omnigent-integration-send id "/clear")
       (let
           ((replacement
             (ert-info
              ("/clear switches the same window to a ready replacement session")
              (condition-case err
                  (omnigent-integration--wait
                   (lambda ()
                     (with-current-buffer (window-buffer window)
                       (and (derived-mode-p
                             'omnigent-conversation-mode)
                            (not
                             (equal
                              id omnigent-conversation-session-id))
                            (omnigent-conversation-ready-p)
                            (current-buffer)))))
                (ert-test-failed
                 (omnigent-integration--log-clear-failure
                  window (nreverse events))
                 (signal (car err) (cdr err)))))))
         (with-current-buffer replacement
           (ert-info
            ("/clear leaves an empty prompt without the previous reply")
            (should (string-suffix-p "> " (buffer-string)))
            (should-not
             (omnigent-integration--message-position reply)))))))))

(defun omnigent-integration--check-side-chat-commands (id)
  "Check that /side and /btw open a side window from session ID."
  (let ((omnigent-side-chat-display-action
         '(display-buffer-in-side-window (side . right))))
    (dolist (command '("/side" "/btw"))
      (save-window-excursion
        (ert-info
         ((format
           "%s opens a separate side chat on the right and clears the prompt"
           command))
         (omnigent-integration-send id command)
         (omnigent-integration--wait
          (lambda ()
            (and (string-suffix-p "> " (buffer-string))
                 (seq-some
                  (lambda (window)
                    (with-current-buffer (window-buffer window)
                      (and (derived-mode-p
                            'omnigent-conversation-mode)
                           (not
                            (equal
                             id omnigent-conversation-session-id))
                           (eq
                            (window-parameter window 'window-side)
                            'right))))
                  (window-list))))))))))

(ert-deftest omnigent-integration-messaging-side-chat ()
  "Open side chats with /side and /btw, then ask a question with /btw.
Reopen it, use the composer shortcut to send a summary,
return to the main chat, ask through the Lisp API and archive the source and side chat."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect nil)
         (prompt "Side chat source prompt")
         (source-reply "The source response is ready.")
         (btw-question "Side chat interactive question")
         (btw-reply "The interactive side chat answered.")
         (api-question "Side chat programmatic question")
         (api-reply "The programmatic side chat answered.")
         (summary-request
          "Please write a short summary of this side chat")
         (summary-reply "The side chat summary is on its way."))
     (dolist (exchange
              (list
               (cons prompt source-reply)
               (cons btw-question btw-reply)
               (cons api-question api-reply)
               (cons summary-request summary-reply)))
       (omnigent-integration-mock-reply
        run
        (car exchange)
        `(((text . ,(cdr exchange)) (stream . t)))))
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let* ((id
                     (omnigent-integration--mock-session
                      run "Side chat journey"))
                    (source
                     (progn
                       (omnigent-conversation-open id)
                       (omnigent-sessions-buffer id)))
                    side
                    result)
               (with-current-buffer source
                 (ert-info
                  ("The source conversation is ready for the first message")
                  (omnigent-integration--wait
                   #'omnigent-conversation-ready-p))
                 (goto-char (point-max))
                 (insert prompt)
                 (omnigent-integration-press "C-c C-c")
                 (ert-info
                  ("The source reply finishes before the side chat opens")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-conversation-ready-p)
                          (equal omnigent-conversation--status "idle")
                          (omnigent-integration--message-position
                           source-reply)))))
                 (omnigent-integration--check-side-chat-commands id)
                 (goto-char (point-max))
                 (insert "/btw " btw-question)
                 (omnigent-integration-press "C-c C-c"))
               (setq
                side
                (ert-info
                 ("/btw opens a conversation in the selected window")
                 (omnigent-integration--wait
                  (lambda ()
                    (let ((buffer
                           (window-buffer (selected-window))))
                      (when (buffer-local-value
                             'omnigent--conversation-side-chat-p
                             buffer)
                        buffer))))))
               (with-current-buffer side
                 (ert-info
                  ("The side chat has its own session")
                  (should-not
                   (equal omnigent-conversation-session-id id)))
                 (ert-info
                  ("The side chat receives the reply to /btw")
                  (omnigent-integration--wait
                   (lambda ()
                     (omnigent-integration--message-position
                      btw-reply))))
                 (let ((host
                        (buffer-local-value
                         'omnigent-conversation-host-id source)))
                   (ert-info
                    ("The side chat uses the source host")
                    (should host)
                    (should
                     (equal omnigent-conversation-host-id host))))
                 (ert-info
                  ("The side chat shows the original question")
                  (should
                   (omnigent-integration--message-position
                    btw-question))))
               (let ((side-id
                      (buffer-local-value
                       'omnigent-conversation-session-id side)))
                 (kill-buffer side)
                 (omnigent-session-list)
                 (let ((position
                        (ert-info
                         ("The side chat appears in the session list")
                         (omnigent-integration--wait
                          (lambda ()
                            (omnigent-integration--session-row
                             id))))))
                   (with-selected-window (get-buffer-window
                                          "*omnigent-sessions*")
                     (goto-char position)
                     (omnigent-session-toggle-tree)))
                 (setq side
                       (omnigent-integration--open-session-row
                        side-id))
                 (with-current-buffer side
                   (ert-info
                    ("The reopened side chat retains its question and reply")
                    (should omnigent--conversation-side-chat-p)
                    (should
                     (omnigent-integration--message-position
                      btw-question))
                    (should
                     (omnigent-integration--message-position
                      btw-reply)))
                   (ert-info
                    ("The side chat is idle before it sends the summary")
                    (omnigent-integration--wait
                     (lambda ()
                       (and (omnigent-conversation-ready-p)
                            (not (omnigent-conversation--busy-p))))))
                   (ert-info
                    ("The empty composer shows the summary shortcut")
                    (omnigent-integration--wait
                     (lambda () omnigent-conversation--summary-hint))
                    (should
                     (equal
                      (overlay-get
                       omnigent-conversation--summary-hint
                       'after-string)
                      " Use C-c C-s to send a summary to the main chat"))
                    (goto-char (point-max))
                    (insert "x")
                    (should-not omnigent-conversation--summary-hint)
                    (delete-char -1)
                    (should omnigent-conversation--summary-hint))
                   (omnigent-integration-press "C-c C-s")
                   (ert-info
                    ("The main chat has focus and the side chat is hidden")
                    (should (eq source (window-buffer)))
                    (should-not (get-buffer-window side))))
                 (with-current-buffer side
                   (ert-info
                    ("The side chat agent replies to the summary request")
                    (omnigent-integration--wait
                     (lambda ()
                       (omnigent-integration--message-position
                        summary-reply))))
                   (ert-info
                    ("The server has the summary request for the main chat")
                    (should
                     (string-search
                      (format
                       "send it to the main chat (session %s) with sys_session_message"
                       id)
                      (json-encode
                       (omnigent-integration--get-json
                        (format "/v1/sessions/%s/items" side-id))))))))
               (let ((buffers (buffer-list)))
                 (omnigent-side-chat-ask
                  id api-question
                  (lambda (status body)
                    (setq result (cons status body))))
                 (ert-info
                  ("The Lisp API returns the expected side chat reply")
                  (omnigent-integration--wait (lambda () result))
                  (should (omnigent-transport-success-p (car result)))
                  (should (equal (cdr result) api-reply)))
                 (dolist (buffer (buffer-list))
                   (when (buffer-local-value
                          'omnigent--conversation-side-chat-p buffer)
                     (ert-info
                      ("The API call opens no new conversation buffer")
                      (should (memq buffer buffers))))))
               (with-current-buffer source
                 (ert-info
                  ("The source composer is empty after the side chat")
                  (should (string-suffix-p "> " (buffer-string))))
                 (ert-info
                  ("The source conversation refuses to send to a main chat")
                  (should-not omnigent-conversation--summary-hint)
                  (should-error
                   (omnigent-integration-press "C-c C-s")
                   :type 'user-error))
                 (dolist (text
                          (list
                           btw-question
                           btw-reply
                           api-question
                           api-reply
                           summary-reply))
                   (ert-info
                    ((format
                      "The source transcript excludes side chat text %S"
                      text))
                    (should-not
                     (omnigent-integration--message-position text)))))
               (let ((side-id
                      (buffer-local-value
                       'omnigent-conversation-session-id side)))
                 (with-current-buffer source
                   (omnigent-integration-press "C-c C-a"))
                 (ert-info
                  ("Archiving the source archives its saved side chat")
                  (omnigent-integration--wait
                   (lambda () (not (buffer-live-p source))))
                  (dolist (session (list side-id id))
                    (should
                     (eq
                      t
                      (alist-get
                       'archived
                       (omnigent-integration--get-json
                        (omnigent-transport--session-path
                         session))))))))))
         (omnigent-disconnect))))))

(ert-deftest omnigent-integration-messaging-interrupt-and-continue ()
  "Interrupt a live Codex reply and continue in the same Codex conversation."
  (omnigent-integration-with-session
   (run id "Interrupt and continue")
   (let ((mock (omnigent-integration-run-mock-url run))
         (first-prompt "Interrupt fixture warmup")
         (long-prompt "Interrupt fixture long turn")
         (follow-up "Interrupt fixture continue")
         (first-reply "Ready to write the report.")
         (final-reply "Continuing the report now.")
         (end-marker "section60")
         (interruption "<turn_aborted>"))
     (omnigent-integration-mock-reply
      run "Interrupt fixture"
      `(((text . ,first-reply))
        ((text
          .
          ,(mapconcat (lambda (index) (format "section%02d" index))
                      (number-sequence 1 60)
                      " "))
         (stream . t) (chunk_delay . 0.4))
        ((text . ,final-reply))))
     (goto-char (point-max))
     (insert first-prompt)
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The first turn finishes before the interruption test")
      (omnigent-integration--wait
       (lambda ()
         (and (omnigent-integration--message-position first-reply)
              (eq
               (omnigent-integration--session-row-face id)
               'omnigent-default)
              (not (omnigent-integration--session-row-spinner id))))))
     (goto-char (point-max))
     (insert long-prompt)
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The reply starts streaming and both spinners are active")
      (omnigent-integration--wait
       (lambda ()
         (and (omnigent-integration--message-position "section04")
              (omnigent-integration--session-row-spinner id)
              (member
               (overlay-get
                omnigent-conversation--busy-overlay 'before-string)
               omnigent-indicator-running))))
      (should-not
       (omnigent-integration--message-position end-marker)))
     (ert-info
      ("Interrupting restores editing and clears both spinners")
      (omnigent-integration-press "C-c C-k")
      (omnigent-integration--wait
       (lambda ()
         (and (not buffer-read-only)
              (eq
               (omnigent-integration--session-row-face id)
               'omnigent-default)
              (not (omnigent-integration--session-row-spinner id))
              (equal
               (overlay-get
                omnigent-conversation--busy-overlay 'before-string)
               " ")))))
     (goto-char (point-max))
     (insert follow-up)
     (omnigent-integration-press "C-c C-c")
     (let
         ((reply
           (ert-info
            ("The conversation receives the final reply after continuation")
            (omnigent-integration--wait
             (lambda ()
               (omnigent-integration--message-position
                final-reply))))))
       (ert-info
        ("The continued turn follows the earlier messages in order")
        (should
         (< (omnigent-integration--message-position first-reply)
            (omnigent-integration--message-position
             follow-up)
            reply))))
     (ert-info
      ("The interrupted reply never reaches its end marker")
      (should-not
       (omnigent-integration--message-position end-marker)))
     (ert-info
      ("Check the follow-up continues the Codex conversation")
      (let* ((omnigent-server-url mock)
             (requests
              (alist-get
               'requests
               (omnigent-integration--get-json "/mock/requests")))
             (continued nil))
        (dolist (request requests)
          (let ((body (json-encode request)))
            (when-let* ((prompt-position
                         (string-search follow-up body)))
              (should-not (string-search "Conversation so far:" body))
              (when-let* ((marker-position
                           (string-search interruption body)))
                (should-not
                 (string-search interruption body
                                (+ marker-position
                                   (length interruption))))
                (when (< marker-position prompt-position)
                  (setq continued t))))))
        (should continued))))))

(defun omnigent-integration--select-text (text)
  "Select TEXT in the current buffer with the keys a user would press."
  (let ((start (omnigent-integration--message-position text)))
    (ert-info ("The reply contains the text to quote") (should start))
    (goto-char start)
    (omnigent-integration-press "C-SPC")
    (goto-char (+ start (length text)))))

(defun omnigent-integration--composer-text ()
  "Return the text in the composer of the current conversation."
  (buffer-substring-no-properties
   omnigent-conversation--prompt-start (point-max)))

(defun omnigent-integration--quote-edit-buffer ()
  "Wait for the quote edit buffer in the selected window and return it."
  (ert-info
   ("The quote editor opens in the selected window")
   (omnigent-integration--wait
    (lambda ()
      (let ((buffer (window-buffer (selected-window))))
        (and (with-current-buffer buffer
               (derived-mode-p 'omnigent-quote-edit-mode))
             buffer))))))

(ert-deftest omnigent-integration-messaging-quote ()
  "Quote parts of an agent reply into the composer or a side chat.
Journeys, in order:
1. Ask the agent, select text in its reply, and quote it in the composer.
2. Fail to quote text that is not from an agent reply.
3. Check focus and point after each quote in the Markdown editor,
   mention a session there with completion, then send both quotes from
   the composer.
4. Collect a quote in the edit buffer and discard it.
5. Collect a quote in the edit buffer and send it in a new side chat."
  (omnigent-integration-with-session
   (run id "Quote journey")
   (let* ((buffer (current-buffer))
          (first "The parser drops empty lines.")
          (second "The writer keeps trailing spaces.")
          (title "QuoteTargetUnique")
          (target (omnigent-integration--mock-session run title))
          (marker
           (format "[Session: \"%s\" id=%s subagent=no]" title target)))
     (omnigent-integration-mock-reply
      run
      "Quote fixture"
      `(((text . ,(concat first "\n\n" second)) (stream . t))))
     (omnigent-integration-mock-reply
      run "Please fix both."
      '(((text . "Fixing both now."))))
     (omnigent-integration-mock-reply
      run "Side quote check."
      '(((text . "Side chat answered."))))
     (goto-char (point-max))
     (insert "Quote fixture: review the parser")
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The completed second reply is ready to quote")
      (omnigent-integration--wait
       (lambda ()
         (and (omnigent-conversation-ready-p)
              (equal omnigent-conversation--status "idle")
              (omnigent-integration--message-position second)))))
     (ert-info
      ("Quote reply text in the composer")
      (omnigent-integration--select-text first)
      (omnigent-integration-run-command
       #'omnigent-conversation-quote-response)
      (should
       (equal
        (omnigent-integration--composer-text) (concat "> " first)))
      (should-not (region-active-p)))
     (ert-info
      ("Fail to quote text that is not from an agent reply")
      ;; Select the user's own prompt.
      (omnigent-integration--select-text
       "Quote fixture: review the parser")
      (should-error
       (omnigent-integration-run-command
        #'omnigent-conversation-quote-response)
       :type 'user-error)
      (deactivate-mark)
      (should
       (equal
        (omnigent-integration--composer-text) (concat "> " first))))
     (ert-info
      ("Collect two quotes and send them from the composer")
      (omnigent-integration--select-text first)
      (omnigent-integration-run-command
       #'omnigent-conversation-quote-response '(4))
      (let ((edit (omnigent-integration--quote-edit-buffer)))
        (should (derived-mode-p 'markdown-mode))
        (should (= (point) (point-max)))
        (goto-char (point-min))
        (pop-to-buffer buffer)
        (omnigent-integration--select-text second)
        (omnigent-integration-run-command
         #'omnigent-conversation-quote-response)
        (should (eq (window-buffer) edit))
        (should (= (point) (point-max)))
        (with-current-buffer edit
          (should
           (equal
            (buffer-string) (concat "> " first "\n\n> " second)))
          (insert "\nPlease fix both. See @QuoteTarget")
          (ert-info
           ("Completion in the quote editor inserts a session button")
           (omnigent-integration--wait
            (lambda () (omnigent-integration--session-row target)))
           (omnigent-integration-run-command #'completion-at-point)
           (should
            (equal
             (get-text-property
              (1- (point)) 'omnigent-session-mention)
             (cons target title))))
          (omnigent-integration-press "C-c C-c"))
        (should-not (buffer-live-p edit)))
      (should (eq (window-buffer (selected-window)) buffer))
      (ert-info
       ("The agent answers the sent quotes")
       (omnigent-integration--wait
        (lambda ()
          (and
           (equal (omnigent-integration--composer-text) "")
           (omnigent-integration--message-position "Please fix both.")
           (omnigent-integration--message-position marker)
           (omnigent-integration--message-position "Fixing both now.")
           (equal omnigent-conversation--status "idle"))))))
     (ert-info
      ("Collect a quote and discard it")
      (let ((before (omnigent-integration--composer-text)))
        (omnigent-integration--select-text second)
        (omnigent-integration-run-command
         #'omnigent-conversation-quote-response '(4))
        (let ((edit (omnigent-integration--quote-edit-buffer)))
          (with-current-buffer edit
            (omnigent-integration-press "C-c C-k"))
          (should-not (buffer-live-p edit)))
        (should
         (equal (omnigent-integration--composer-text) before))))
     (ert-info
      ("Collect a quote and put it in a new side chat")
      (omnigent-integration--select-text second)
      (omnigent-integration-run-command
       #'omnigent-conversation-quote-response '(4))
      (let ((edit (omnigent-integration--quote-edit-buffer)))
        (with-current-buffer edit
          (goto-char (point-max))
          (insert "\nSide quote check.")
          (omnigent-integration-press "C-c C-s"))
        (let ((side
               (condition-case err
                   (omnigent-integration--wait
                    (lambda ()
                      (seq-find
                       (lambda (candidate)
                         (and
                          (not (eq candidate buffer))
                          (with-current-buffer candidate
                            (derived-mode-p
                             'omnigent-conversation-mode))
                          (with-current-buffer candidate
                            (and
                             (omnigent-integration--message-position
                              "Side quote check.")
                             (omnigent-integration--message-position
                              "Side chat answered.")))))
                       (buffer-list))))
                 (ert-test-failed
                  ;; Show where the quote went.
                  (message
                   "Quote edit buffer live: %S; conversations: %S"
                   (buffer-live-p edit)
                   (mapcar
                    (lambda (candidate)
                      (with-current-buffer candidate
                        (list
                         (buffer-name)
                         omnigent--conversation-side-chat-p
                         (omnigent-conversation-ready-p)
                         (buffer-substring-no-properties
                          (max (point-min) (- (point-max) 200))
                          (point-max)))))
                    (seq-filter
                     (lambda (candidate)
                       (with-current-buffer candidate
                         (derived-mode-p
                          'omnigent-conversation-mode)))
                     (buffer-list))))
                  (signal (car err) (cdr err))))))
          (should
           (buffer-local-value
            'omnigent--conversation-side-chat-p side))
          (omnigent-integration--wait
           (lambda () (not (buffer-live-p edit))))))))))

(defun omnigent-integration--queue-entry (text)
  "Return the start of the queued message whose text is TEXT, or nil.
Return nil unless the message carries a queue entry."
  (when-let* ((position
               (omnigent-integration--message-position text)))
    (and (get-text-property
          position 'omnigent-conversation-queue-entry)
         position)))

(defun omnigent-integration--queue-label (text)
  "Return the label shown before the queued message TEXT, or nil."
  (when-let* ((position (omnigent-integration--queue-entry text)))
    (save-excursion
      (goto-char position)
      (and (looking-back "\\[\\([a-z]+\\)\\] > "
                         (line-beginning-position))
           (match-string-no-properties 1)))))

(ert-deftest omnigent-integration-messaging-queue ()
  "Queue messages during a turn, edit, delete, and steer them.
Journeys, in order:
1. Queue two messages with a prefix argument while a reply streams.
2. Press e on the first queued message, edit it in its own buffer,
   mention a session there with completion, and see the message after
   it held until the edit is saved.
3. Press d on the second queued message to delete it.
4. Queue a third message and press s to steer it into the running turn.
5. See the edited message sent when the turn ends, and reopen the
   session to see the steered and edited messages in the history,
   without the deleted or original text."
  (unless (executable-find "codex")
    (error "The messaging integration test requires codex on PATH"))
  (omnigent-integration-with-session
   (run id "Messaging queue journey")
   (let*
       ((buffer (current-buffer))
        (target
         (omnigent-integration--mock-session run "QueueTargetUnique"))
        (first "Queue fixture first queued")
        (edited "Queue fixture revised message")
        (second "Queue fixture second queued")
        (steered "Queue fixture steered")
        (long-reply
         "Queue turn starts and streams slowly so that messages can wait in the queue while this reply is still arriving from the model.")
        (edited-reply "Queue fixture edited reply."))
     (omnigent-integration-mock-reply
      run
      "Queue fixture start"
      `(((text . ,long-reply) (stream . t) (chunk_delay . 0.35))))
     (omnigent-integration-mock-reply
      run edited `(((text . ,edited-reply) (stream . t))))
     (goto-char (point-max))
     (insert "Queue fixture start: write a long reply")
     (omnigent-integration-press "C-c C-c")
     (ert-info
      ("The first turn starts streaming before the next message is queued")
      (omnigent-integration--wait
       (lambda ()
         (omnigent-integration--message-position
          "Queue turn starts"))))
     (ert-info
      ("Queue two messages with a prefix argument")
      (dolist (text (list first second))
        (goto-char (point-max))
        (insert text)
        (omnigent-integration-press "C-c C-c" '(4))
        (omnigent-integration--wait
         (lambda ()
           (equal
            (omnigent-integration--queue-label text) "queued"))))
      (should
       (< (omnigent-integration--queue-entry first)
          (omnigent-integration--queue-entry second)))
      (should-not
       (omnigent-integration--message-position
        (concat "[steering] > " first))))
     (ert-info
      ("Press e to edit the first queued message")
      (goto-char (omnigent-integration--queue-entry first))
      (omnigent-integration-press "e")
      (let ((edit (current-buffer)))
        (should (derived-mode-p 'omnigent-queue-edit-mode))
        (should (equal (buffer-string) first))
        (with-current-buffer buffer
          (should
           (equal
            (omnigent-integration--queue-label first) "editing"))
          (should
           (equal (omnigent-integration--queue-label second) "held")))
        (erase-buffer)
        (insert edited " @QueueTarget")
        (ert-info
         ("Completion in the queue editor inserts a session button")
         (omnigent-integration--wait
          (lambda () (omnigent-integration--session-row target)))
         (omnigent-integration-run-command #'completion-at-point)
         (should
          (equal
           (get-text-property (1- (point)) 'omnigent-session-mention)
           (cons target "QueueTargetUnique"))))
        (omnigent-integration-press "C-c C-c")
        (should-not (buffer-live-p edit)))
      (set-buffer buffer)
      (should
       (equal (omnigent-integration--queue-label edited) "queued"))
      (should-not (omnigent-integration--queue-entry first)))
     (ert-info
      ("Press d to delete the second queued message")
      (goto-char (omnigent-integration--queue-entry second))
      (omnigent-integration-press "d")
      (omnigent-integration--wait
       (lambda ()
         (not (omnigent-integration--message-position second)))))
     (ert-info
      ("Queue a message and press s to steer it now")
      (goto-char (point-max))
      (insert steered)
      (omnigent-integration-press "C-c C-c" '(4))
      (goto-char
       (omnigent-integration--wait
        (lambda () (omnigent-integration--queue-entry steered))))
      (omnigent-integration-press "s")
      (omnigent-integration--wait
       (lambda () (not (omnigent-integration--queue-entry steered))))
      (should
       (equal (omnigent-integration--queue-label edited) "queued")))
     (ert-info
      ("See the edited message sent when the turn ends")
      (omnigent-integration--wait
       (lambda ()
         (and (omnigent-integration--message-position edited-reply)
              (not (omnigent-integration--queue-entry edited))
              (omnigent-conversation-ready-p)))))
     (kill-buffer buffer)
     (ert-info
      ("Reopen the session and check the sent messages")
      (with-current-buffer (omnigent-integration--open-session-row id)
        (omnigent-integration--wait
         (lambda ()
           (omnigent-integration--message-position edited-reply)))
        (omnigent-integration--check-message-history
         (list steered edited edited-reply))
        (should-not (omnigent-integration--message-position second))
        (should-not
         (omnigent-integration--message-position first)))))))

(ert-deftest omnigent-integration-messaging-fired-reminder ()
  "Open the folded prompt of a message in the server reminder format."
  (omnigent-integration-with-session
   (run id "Fired reminder")
   (omnigent-integration-mock-reply
    run "Check build" '(((text . "Build passed"))))
   (omnigent-integration-send
    id
    "[Reminder: Build — set for 2026-05-10 14:30 UTC]\nCheck build")
   (omnigent-integration--wait
    (lambda ()
      (and (equal omnigent-conversation--status "idle")
           (omnigent-integration--message-position "Build passed"))))
   (dotimes (pass 2)
     (when (= pass 1)
       (omnigent-integration-run-command
        #'omnigent-conversation-reconnect)
       (omnigent-integration--wait #'omnigent-conversation-ready-p))
     (goto-char (point-min))
     (should (search-forward "▶ Reminder: Build" nil t))
     (beginning-of-line)
     (push-button)
     (goto-char (point-min))
     (should (search-forward "▼ Reminder: Build" nil t))
     (beginning-of-line)
     (save-excursion
       (should (search-forward "Check build" nil t))
       (should-not (invisible-p (1- (point)))))
     (push-button))))

(ert-deftest omnigent-integration-messaging-background-processes ()
  "See the spinner and muted fold marker for background processes.
Open the block to list the processes, open a process to read its
command, and see the block disappear when the processes finish."
  (omnigent-integration-with-session
   (run id "Background processes journey")
   (omnigent-integration--wait #'omnigent-conversation-ready-p)
   (omnigent-integration--report-background-processes
    id
    '(((id . "ci")
       (status . "running")
       (description . "Wait for CI")
       (command . "sleep 120"))
      ((id . "tests") (status . "running") (command . "make test"))))
   (ert-info
    ("The block above the composer counts the running processes")
    (omnigent-integration--wait
     (lambda ()
       (goto-char (point-min))
       (search-forward "▶ 2 background processes" nil t)))
    (beginning-of-line)
    (should (< (point) omnigent-conversation--prompt-start))
    (should (eq (get-text-property (point) 'face) 'omnigent-shadow))
    (let ((prefix
           (overlay-get
            (alist-get
             "background:" omnigent-conversation--status-overlays
             nil nil #'equal)
            'line-prefix)))
      (should
       (eq (get-text-property 0 'face prefix) 'omnigent-shadow)))
    (should-not
     (string-search "background" omnigent-conversation-header-text))
    (ert-info
     ("The composer keeps its position below the closed block")
     (should-not
      (invisible-p (1- omnigent-conversation--composer-label)))
     (should-not
      (save-excursion (search-forward "Wait for CI" nil t)))))
   (omnigent-integration-press "C-c @ C-e")
   (ert-info
    ("Opening the block lists each process with its status")
    (should (looking-at "▼ 2 background processes$"))
    (save-excursion
      (should (search-forward "⣼ Wait for CI" nil t))
      (beginning-of-line)
      (should (looking-at "▶ ⣼ Wait for CI$"))
      (should-not (invisible-p (point))))
    (save-excursion
      (should (search-forward "⣼ make test" nil t))
      (beginning-of-line)
      (should (looking-at "▶ ⣼ make test$"))
      (should-not (invisible-p (point))))
    (save-excursion
      (should (search-forward "sleep 120" nil t))
      (should (invisible-p (match-beginning 0)))))
   (search-forward "Wait for CI")
   (beginning-of-line)
   (omnigent-integration-press "C-c @ C-e")
   (ert-info
    ("Opening a process shows its command")
    (should (looking-at "▼ ⣼ Wait for CI$"))
    (forward-line 1)
    (should (looking-at "sleep 120$"))
    (should-not (invisible-p (point))))
   (omnigent-integration--report-background-processes id nil)
   (ert-info
    ("The block disappears when the processes finish")
    (omnigent-integration--wait
     (lambda ()
       (goto-char (point-min))
       (not (search-forward "background process" nil t))))
    (should-not
     (alist-get "background:" omnigent-conversation--status-overlays
                nil nil #'equal)))))

;; Journal plan and to-do list journeys

(defun omnigent-integration--plan-session (run)
  "Start a session on RUN with an agent that can write the session journal.
Upload a bundled Omnigent agent, whose built-in tools include the journal
tools, so the mock model can write the plan in a real turn."
  (let ((bundle
         (expand-file-name "plan"
                           (omnigent-integration-run-root run))))
    (make-directory bundle t)
    (with-temp-file (expand-file-name "config.yaml" bundle)
      (insert
       "spec_version: 1\nexecutor:\n  type: omnigent\n"
       "  auth: {type: provider, name: test-mock}\n"
       "  config: {harness: openai-agents}\n"
       "llm: {model: mock-model}\n"
       "os_env: {type: caller_process, cwd: ., sandbox: {type: none}}\n"
       "name: plan-fixture\nprompt: Plan the work in the journal.\n"))
    (omnigent-integration--bundle-session
     run bundle "Plan journey" "mock-model" '("config.yaml"))))

(defun omnigent-integration--journal-call (id tool arguments)
  "Return a mock tool call ID of journal TOOL with ARGUMENTS."
  `((call_id . ,id)
    (name . ,tool)
    (arguments . ,(json-encode arguments))))

(ert-deftest omnigent-integration-messaging-watchers ()
  "Approve a watch, open its status, decline cancellation, then cancel it."
  (omnigent-integration-with-run
   run
   (let ((omnigent-server-url
          (omnigent-integration-run-server-url run))
         (omnigent-auth-token-function nil)
         (omnigent-open-session-list-on-connect t)
         (prompt "Watch the fixture"))
     (omnigent-integration-mock-reply
      run prompt
      `(((tool_calls
          .
          [,(omnigent-integration--journal-call
             "start-watch" "sys_watch_set"
             '((command . "echo stable") (note . "Check fixture")))]))
        ((text . "Monitoring fixture")))
      ["sys_watch_set"])
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id (omnigent-integration--plan-session run)))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (ert-info
                  ("Open the watcher session")
                  (omnigent-integration--wait
                   #'omnigent-conversation-ready-p))
                 (omnigent-integration-send id prompt)
                 (ert-info
                  ("Approve the check command")
                  (widget-apply
                   (omnigent-integration--wait
                    (lambda ()
                      (seq-find
                       (lambda (widget)
                         (and
                          (widget-get widget :response-action)
                          (equal (widget-value widget) "Approve")))
                       omnigent-conversation--widgets)))
                   :action))
                 (ert-info
                  ("Wait for the first turn to finish before requesting cancellation")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-integration--message-position
                           "Monitoring fixture")
                          (not (omnigent-conversation--busy-p))))))
                 (ert-info
                  ("Open the watch block")
                  (goto-char (point-min))
                  (should
                   (search-forward "▶ Watch 1 background process"
                                   nil t))
                  (beginning-of-line)
                  (omnigent-integration-press "C-c @ C-e")
                  (should (search-forward "Check fixture" nil t))
                  (beginning-of-line))
                 (let* ((watch
                         (get-text-property
                          (point) 'omnigent-watch-id))
                        (request
                         (concat
                          "Call sys_watch_cancel with watch_id "
                          watch))
                        (path (format "/v1/sessions/%s/items" id)))
                   (ert-info
                    ("Declining sends no cancellation message")
                    (should watch)
                    (omnigent-integration-answering
                     '(("^Ask the agent" . nil))
                     (omnigent-integration-press "C-c C-k"))
                    (should-not
                     (string-search
                      request
                      (json-encode
                       (omnigent-integration--get-json path)))))
                   (omnigent-integration-mock-reply
                    run request
                    `(((tool_calls
                        .
                        [,(omnigent-integration--journal-call
                           "stop-watch"
                           "sys_watch_cancel"
                           `((watch_id . ,watch)))]))
                      ((text . "Stopped monitoring")))
                    ["sys_watch_cancel"])
                   (omnigent-integration-answering
                    '(("^Ask the agent" . t))
                    (omnigent-integration-press "C-c C-k"))
                   (ert-info
                    ("The agent finishes the cancellation turn")
                    (condition-case err
                        (omnigent-integration--wait
                         (lambda ()
                           (omnigent-integration--message-position
                            "Stopped monitoring")))
                      (ert-test-failed
                       (message "Watcher transcript: %s"
                                (buffer-string))
                       (message "Watcher items: %S"
                                (omnigent-integration--get-json path))
                       (signal (car err) (cdr err)))))
                   (ert-info
                    ("The server records the request and the tool result")
                    (let ((items
                           (json-encode
                            (omnigent-integration--get-json path))))
                      (should (string-search request items))
                      (should (string-search "cancelled" items))))
                   (ert-info
                    ("The cancelled watcher disappears")
                    (should-not
                     (string-search
                      "Watch 1 background process"
                      (buffer-string))))))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(defun omnigent-integration--plan-heading ()
  "Return the start of the plan block heading, or nil."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward "^. Plan: " nil t)
      (match-beginning 0))))

(defun omnigent-integration--report-plan (id)
  "Print the plan state of session ID for a failed plan journey.
Print the conversation's step statuses and text after the transcript,
then the server's journal, so the log shows which side is stale."
  (let ((statuses nil))
    (when omnigent-conversation--plan-statuses
      (maphash
       (lambda (step status)
         (push (cons step status) statuses))
       omnigent-conversation--plan-statuses))
    (message "Plan statuses: %S" statuses)
    (message "Conversation tail:\n%s"
             (buffer-substring-no-properties
              (max (point-min) (- (point-max) 3000)) (point-max)))
    (message "Journal: %S"
             (omnigent-integration--get-json
              (format "/v1/sessions/%s/journal?order=asc&limit=50"
                      id)))))

(ert-deftest omnigent-integration-messaging-plan ()
  "See the agent's plan above the composer and read a failed step.
See the spinner on the plan while a step runs, the failure in the
heading, the steps and the failure text, and the plan disappear when
every step is done."
  (omnigent-integration-with-run
   run
   (let* ((omnigent-server-url
           (omnigent-integration-run-server-url run))
          (omnigent-auth-token-function nil)
          (omnigent-open-session-list-on-connect t)
          (mock (omnigent-integration-run-mock-url run))
          (prompt "Plan the fixture fix")
          (retry "Retry the fixture fix")
          (steps
           [((id . "look")
             (name . "Investigate")
             (goal . "Find the cause.")
             (depends_on . []))
            ((id . "fix")
             (name . "Fix")
             (goal . "Change the handler.")
             (depends_on . ["look"]))]))
     (omnigent-integration-mock-reply
      run prompt
      `(((tool_calls
          .
          [,(omnigent-integration--journal-call
             "plan-write" "sys_journal_write_plan"
             `((name . "Fix the bug") (steps . ,steps)))]))
        ((tool_calls
          .
          [,(omnigent-integration--journal-call
             "plan-look-started" "sys_journal_write_status"
             '((step . "look") (status . "started")))]))
        ((block . t)
         (gate . "plan")
         (tool_calls
          .
          [,(omnigent-integration--journal-call
             "plan-look-done" "sys_journal_write_status"
             '((step . "look")
               (status . "done")
               (text . "Found it.")))]))
        ((tool_calls
          .
          [,(omnigent-integration--journal-call
             "plan-fix-failed" "sys_journal_write_status"
             '((step . "fix")
               (status . "failed")
               (text . "The tests time out.")))]))
        ((text . "The fix failed.")))
      ["sys_journal_write_plan"])
     (omnigent-integration-mock-reply
      run retry
      `(((tool_calls
          .
          [,(omnigent-integration--journal-call
             "plan-fix-done" "sys_journal_write_status"
             '((step . "fix") (status . "done") (text . "Fixed.")))]))
        ((text . "The fix works.")))
      ["sys_journal_write_status"])
     (save-window-excursion
       (unwind-protect
           (progn
             (omnigent-connect omnigent-server-url)
             (let ((id (omnigent-integration--plan-session run)))
               (with-current-buffer
                   (omnigent-integration--open-session-row id)
                 (omnigent-integration--wait
                  #'omnigent-conversation-ready-p)
                 (omnigent-integration-send id prompt)
                 (ert-info
                  ("A running step spins the plan heading")
                  (omnigent-integration--wait
                   (lambda ()
                     (when-let*
                         ((heading
                           (omnigent-integration--plan-heading))
                          (overlay
                           (alist-get
                            "plan:"
                            omnigent-conversation--status-overlays
                            nil
                            nil
                            #'equal))
                          (prefix (overlay-get overlay 'line-prefix)))
                       (and (= (overlay-start overlay) heading)
                            (eq
                             (get-text-property 0 'face prefix)
                             'omnigent-shadow)))))
                  (goto-char (omnigent-integration--plan-heading))
                  (should (looking-at "▶ Plan: 0/2 done$"))
                  (should
                   (< (point) omnigent-conversation--prompt-start)))
                 (omnigent-integration--release-delegation-gate
                  mock "plan")
                 (ert-info
                  ("The heading shows the failed step in the error face")
                  (omnigent-integration--wait
                   (lambda ()
                     (and (omnigent-conversation-ready-p)
                          (save-excursion
                            (goto-char (point-min))
                            (search-forward
                             "▶ Plan: 1/2 done, 1 failed"
                             nil t)))))
                  (goto-char (omnigent-integration--plan-heading))
                  (search-forward "Plan:")
                  (should
                   (eq
                    (get-text-property
                     (match-beginning 0) 'face)
                    'omnigent-status-failed))
                  (should-not
                   (overlay-get
                    (alist-get
                     "plan:" omnigent-conversation--status-overlays
                     nil nil #'equal)
                    'line-prefix)))
                 (goto-char (omnigent-integration--plan-heading))
                 (omnigent-integration-press "C-c @ C-e")
                 (ert-info
                  ("Opening the plan lists the steps with their status")
                  (should (looking-at "▼ Plan: 1/2 done, 1 failed$"))
                  (save-excursion
                    (should (search-forward "▶ ✓ Investigate" nil t)))
                  (save-excursion
                    (should (search-forward "▶ x Fix" nil t))
                    (should
                     (eq
                      (get-text-property (1- (point)) 'face)
                      'omnigent-status-failed))))
                 (search-forward "x Fix")
                 (beginning-of-line)
                 (omnigent-integration-press "C-c @ C-e")
                 (ert-info
                  ("Opening the failed step shows why it failed and its goal")
                  (should (looking-at "▼ x Fix$"))
                  (forward-line 1)
                  (should (looking-at "The tests time out\\.$"))
                  (should-not (invisible-p (point)))
                  (should
                   (search-forward "Change the handler." nil t)))
                 (omnigent-integration-send id retry)
                 (ert-info
                  ("The plan disappears when every step is done")
                  (condition-case err
                      (omnigent-integration--wait
                       (lambda ()
                         (and
                          (omnigent-conversation-ready-p)
                          (not
                           (omnigent-integration--plan-heading)))))
                    (ert-test-failed
                     (omnigent-integration--report-plan id)
                     (signal (car err) (cdr err))))
                  (should-not
                   (alist-get
                    "plan:" omnigent-conversation--status-overlays
                    nil nil #'equal))))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

(defun omnigent-integration--report-todos (id todos)
  "Report TODOS as the harness's own to-do list of session ID.
TODOS is a list of alists with `content', `status' and `activeForm'.
Post the harness event because the mock model cannot run a harness
to-do tool, and the harness forwards the list outside the model turn."
  (omnigent-integration--post-json
   (concat
    omnigent-server-url
    (omnigent-transport--session-path id "/events"))
   `((type . "external_session_todos")
     (data (todos . ,(vconcat todos))))))

(ert-deftest omnigent-integration-messaging-todo-list ()
  "See the agent's own to-do list above the composer and open it.
See the done count, the check, animated dots and pending circle, the wording of
the item in progress, and the list disappear when every item is done."
  (omnigent-integration-with-session
   (run id "To-do list journey")
   (omnigent-integration--wait #'omnigent-conversation-ready-p)
   (omnigent-integration--report-todos
    id
    '(((content . "Write tests")
       (status . "completed")
       (activeForm . "Writing tests"))
      ((content . "Fix the bug")
       (status . "in_progress")
       (activeForm . "Fixing the bug"))
      ((content . "Ship")
       (status . "pending")
       (activeForm . "Shipping"))))
   (ert-info
    ("The block above the composer counts the done items")
    (omnigent-integration--wait
     (lambda ()
       (goto-char (point-min))
       (search-forward "▶ Tasks: 1/3 done" nil t)))
    (beginning-of-line)
    (should (< (point) omnigent-conversation--prompt-start))
    (search-forward "Tasks:")
    (should
     (eq
      (get-text-property (match-beginning 0) 'face) 'omnigent-shadow))
    (beginning-of-line))
   (omnigent-integration-press "C-c @ C-e")
   (ert-info
    ("Opening the block lists each item with its status")
    (should (looking-at "▼ Tasks: 1/3 done$"))
    (save-excursion
      (should (search-forward "✓ Write tests" nil t))
      (should (search-forward "⣼ Fixing the bug" nil t))
      (let* ((start (match-beginning 0))
             (frame (get-char-property start 'display)))
        (should (member frame omnigent-indicator-running))
        (should
         (eq (get-text-property start 'face) 'omnigent-default))
        (omnigent-integration--wait
         (lambda ()
           (not (equal frame (get-char-property start 'display))))))
      (should (search-forward "○ Ship" nil t))))
   (omnigent-integration--report-todos
    id
    '(((content . "Write tests")
       (status . "completed")
       (activeForm . "Writing tests"))
      ((content . "Fix the bug")
       (status . "completed")
       (activeForm . "Fixing the bug"))
      ((content . "Ship")
       (status . "completed")
       (activeForm . "Shipping"))))
   (ert-info
    ("The block disappears when every item is done")
    (omnigent-integration--wait
     (lambda ()
       (goto-char (point-min))
       (not (search-forward "Tasks:" nil t)))))))

;;; omnigent-integration-messaging-test.el ends here
