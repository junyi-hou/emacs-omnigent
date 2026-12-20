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
  "Post a completed assistant message with an image to session ID."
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
  "Check the image and its surrounding text in the current transcript."
  (let*
      ((text
        "Before the screenshot.\n[screenshot.png]\nAfter the screenshot.")
       (start
        (omnigent-integration--wait
         (lambda () (omnigent-integration--message-position text))))
       (image (+ start (length "Before the screenshot.\n"))))
    (should
     (= (how-many (regexp-quote text) (point-min) (point-max)) 1))
    (should (get-text-property image 'read-only))
    (should
     (equal (get-text-property image 'display) '(image :type png)))))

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
  "Send messages, watch replies stream, reopen the session, and disconnect."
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
               ;; Batch CI has no graphical frame. Check the display property
               ;; and image bytes at the boundary to the Emacs image library.
               (cl-letf (((symbol-function 'display-images-p)
                          (lambda (&rest _) t))
                         ((symbol-function 'create-image)
                          (lambda (bytes type data-p &rest _)
                            (should data-p)
                            (should (eq type 'png))
                            (should (string-prefix-p "\x89PNG" bytes))
                            '(image :type png))))
                 (with-current-buffer buffer
                   (omnigent-integration--post-assistant-image id)
                   (omnigent-integration--check-assistant-image)
                   (kill-buffer buffer))
                 (let ((reopened
                        (omnigent-integration--open-session-row id)))
                   (with-current-buffer reopened
                     (omnigent-integration--check-messaging-history
                      history)
                     (omnigent-integration--check-assistant-image)
                     (should (string-suffix-p "> " (buffer-string))))
                   (omnigent-integration--check-messaging-disconnect
                    id reopened host)))))
         (when omnigent-sessions-updates
           (omnigent-disconnect)))))))

;;; omnigent-integration-messaging-test.el ends here
