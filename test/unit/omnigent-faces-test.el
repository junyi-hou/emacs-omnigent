;;; omnigent-faces-test.el --- Shared face tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'omnigent-faces)

(ert-deftest omnigent-running-indicator-spans-four-rows ()
  "Check that each Braille frame has dots in the top and bottom rows."
  (dolist (frame omnigent-indicator-running)
    (let ((dots (- (string-to-char frame) #x2800)))
      (should (/= 0 (logand dots #x09)))
      (should (/= 0 (logand dots #xc0))))))

(ert-deftest omnigent-indicators-share-animation ()
  "Animate unrelated lists in sync without changing static indicators."
  (let ((buffer (generate-new-buffer " *omnigent-indicators*"))
        timer)
    (unwind-protect
        (with-current-buffer buffer
          (omnigent-indicator-insert "!" 'omnigent-status-attention)
          (should-not omnigent--indicator-timer)
          (let ((first
                 (omnigent-indicator-insert
                  '("a" "b") 'omnigent-default)))
            (setq timer omnigent--indicator-timer)
            (let ((second
                   (omnigent-indicator-insert
                    '("1" "2" "3") 'omnigent-shadow)))
              (should (eq timer omnigent--indicator-timer))
              (dotimes (_ 2)
                (omnigent--indicator-tick buffer))
              (should (equal (overlay-get first 'display) "a"))
              (should (equal (overlay-get second 'display) "3"))
              (should
               (eq
                (get-text-property 0 'face
                                   (overlay-get second 'display))
                'omnigent-shadow))
              (should (equal (buffer-string) "!a1"))
              (erase-buffer)
              (omnigent--indicator-tick buffer)
              (should-not (memq timer timer-list))))
          (omnigent-indicator-insert
           omnigent-indicator-running 'omnigent-default)
          (setq timer omnigent--indicator-timer)
          (fundamental-mode)
          (should-not (memq timer timer-list))
          (omnigent-indicator-insert
           omnigent-indicator-running 'omnigent-default)
          (setq timer omnigent--indicator-timer))
      (kill-buffer buffer))
    (should-not (memq timer timer-list))))

(ert-deftest omnigent-status-inheritance ()
  "Use shared faces with theme defaults."
  (pcase-dolist (`(,face ,parent)
                 '((omnigent-default default)
                   (omnigent-shadow shadow)
                   (omnigent-resolved omnigent-shadow)
                   (omnigent-status-running font-lock-function-name-face)
                   (omnigent-status-succeeded success)
                   (omnigent-status-unread success)
                   (omnigent-status-attention warning)
                   (omnigent-status-failed error)))
    (should (eq (face-attribute face :inherit) parent))))

(provide 'omnigent-faces-test)
;;; omnigent-faces-test.el ends here
