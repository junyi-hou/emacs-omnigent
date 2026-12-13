;;; omnigent-paste-test.el --- Composer paste tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-paste-file-before-image ()
  "Upload a copied file even if the clipboard also offers a preview."
  (with-temp-buffer
    (let ((major-mode 'omnigent-conversation-mode)
          (omnigent-conversation--prompt-start (point-marker))
          (select-enable-clipboard t)
          uploaded)
      (cl-letf (((symbol-function 'gui-get-selection)
                 (lambda (_selection target)
                   (pcase target
                     ('TARGETS [STRING image/png text/uri-list])
                     ('text/uri-list "file:///tmp/a%20b.txt\r\n"))))
                ((symbol-function 'omnigent-conversation-upload-file)
                 (lambda (file) (setq uploaded file))))
        (omnigent-conversation-paste)
        (should (equal uploaded "/tmp/a b.txt"))))))

(ert-deftest omnigent-paste-image-cleans-up ()
  "Preserve image bytes and remove the temporary file on upload failure."
  (let ((bytes (unibyte-string 137 80 78 71 13 10 0 255))
        path
        data)
    (cl-letf (((symbol-function 'omnigent-conversation-upload-file)
               (lambda (file)
                 (setq path file)
                 (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally file)
                   (setq data (buffer-string)))
                 (user-error "Upload failed"))))
      (should-error
       (omnigent--paste-image bytes ".png")
       :type 'user-error)
      (should (equal data bytes))
      (should-not (file-exists-p path)))))

(ert-deftest omnigent-paste-text-uses-yank ()
  "Keep a copied path as text and allow yank-pop."
  (with-temp-buffer
    (let ((major-mode 'omnigent-conversation-mode)
          (omnigent-conversation--prompt-start (point-marker))
          (kill-ring '("file:///tmp/a" "previous"))
          (kill-ring-yank-pointer nil)
          (interprogram-paste-function nil)
          (select-enable-clipboard t))
      (cl-letf (((symbol-function 'gui-get-selection)
                 (lambda (_selection _target) [STRING])))
        (setq kill-ring-yank-pointer kill-ring)
        (omnigent-conversation-paste)
        (should (equal (buffer-string) "file:///tmp/a"))
        (should (eq this-command 'yank))))))

(ert-deftest omnigent-paste-evil-registers ()
  "Handle clipboard pastes and leave named registers to Evil."
  (require 'evil)
  (with-temp-buffer
    (let ((major-mode 'omnigent-conversation-mode)
          (omnigent-conversation--prompt-start (point-marker))
          (select-enable-clipboard t)
          (uploads 0))
      (cl-letf (((symbol-function 'gui-get-selection)
                 (lambda (_selection target)
                   (if (eq target 'TARGETS)
                       [image/png]
                     "png")))
                ((symbol-function 'omnigent--paste-image)
                 (lambda (&rest _) (setq uploads (1+ uploads))))
                ((symbol-function 'evil-get-register)
                 (lambda (_register &rest _) "named")))
        (evil-paste-before 1 ?a)
        (should (equal (buffer-string) "named"))
        (evil-paste-after 1)
        (evil-paste-before 1)
        (setq select-enable-clipboard nil)
        (evil-paste-before 1 ?+)
        (should (= uploads 3))))))

;;; omnigent-paste-test.el ends here
