;;; omnigent-integration-memory-test.el --- Personal memory journeys -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

(defun omnigent-integration-memory-ready (buffer)
  "Wait for BUFFER to finish loading memory."
  (omnigent-integration--wait
   (lambda ()
     (not (buffer-local-value 'omnigent-memory--busy buffer))))
  (switch-to-buffer buffer))

(ert-deftest omnigent-integration-memory-manage ()
  "Check the draft header, save, read, edit and delete a note."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=memory")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil)
           (url "/v1/memory/entry?path=%2Fuser%2Ftesting"))
       (save-window-excursion
         (omnigent-integration-run-command #'omnigent-memory)
         (let ((list-buffer (current-buffer)))
           (omnigent-integration-memory-ready list-buffer)
           (omnigent-integration-answering
            '((omnigent-memory-menu "c")
              ("Memory path" . "/user/testing")
              ("Description" . "Tests"))
            (omnigent-integration-press "?"))
           (should (derived-mode-p 'markdown-mode))
           (ert-info
            ("Save and cancel precede the memory path")
            (should
             (string-prefix-p
              "  C-c C-c Save  C-c C-k Cancel  /user/testing"
              (format-mode-line header-line-format))))
           (insert "Run tests")
           (omnigent-integration-press "C-c C-c")
           (let ((draft (current-buffer)))
             (omnigent-integration--wait
              (lambda () (not (buffer-live-p draft)))))
           (omnigent-integration-memory-ready list-buffer)
           (goto-char (point-min))
           (should (equal (tabulated-list-get-id) "/user/testing"))
           (should
            (equal
             "Run tests"
             (alist-get
              'content (omnigent-integration--get-json url))))
           (omnigent-integration-answering
            '((omnigent-memory-menu "RET"))
            (omnigent-integration-press "?"))
           (omnigent-integration-memory-ready list-buffer)
           (let ((viewer (get-buffer "*Memory /user/testing*")))
             (should (buffer-live-p viewer))
             (with-current-buffer viewer
               (should buffer-read-only)
               (should (equal (buffer-string) "Run tests")))
             (kill-buffer viewer))
           (omnigent-integration-answering
            '((omnigent-memory-menu "e"))
            (omnigent-integration-press "?"))
           (omnigent-integration-memory-ready list-buffer)
           (switch-to-buffer "*Memory /user/testing*")
           (should (derived-mode-p 'omnigent-memory-edit-mode))
           (goto-char (point-max))
           (insert " first")
           (let ((draft (current-buffer)))
             (omnigent-integration-press "C-c C-c")
             (omnigent-integration--wait
              (lambda () (not (buffer-live-p draft)))))
           (omnigent-integration-memory-ready list-buffer)
           (should
            (equal
             "Run tests first"
             (alist-get
              'content (omnigent-integration--get-json url))))
           (omnigent-integration-answering
            '((omnigent-memory-menu "d") ("Description" . "Priority"))
            (omnigent-integration-press "?"))
           (omnigent-integration-memory-ready list-buffer)
           (let ((entry (omnigent-integration--get-json url)))
             (should
              (equal "Priority" (alist-get 'description entry)))
             (should
              (equal "Run tests first" (alist-get 'content entry))))
           (omnigent-integration-answering
            '((omnigent-memory-menu "k") ("Delete memory" . nil))
            (omnigent-integration-press "?"))
           (should
            (equal
             "Priority"
             (alist-get
              'description (omnigent-integration--get-json url))))
           (omnigent-integration-answering
            '((omnigent-memory-menu "k") ("Delete memory" . t))
            (omnigent-integration-press "?"))
           (omnigent-integration-memory-ready list-buffer)
           (should-not tabulated-list-entries)
           (should
            (seq-empty-p
             (alist-get
              'entries
              (omnigent-integration--get-json
               "/v1/memory/entries"))))))))))

(ert-deftest omnigent-integration-memory-toggle ()
  "Change agent access, reopen memory and restore the initial choice."
  (let ((omnigent-integration--server-environment
         '("OMNIGENT_FEATURES=memory")))
    (omnigent-integration-with-run
     run
     (let ((omnigent-server-url
            (omnigent-integration-run-server-url run))
           (omnigent-auth-token-function nil))
       (save-window-excursion
         (omnigent-integration-run-command #'omnigent-memory)
         (omnigent-integration-memory-ready (current-buffer))
         (let ((initial omnigent-memory--enabled))
           (should initial)
           (dotimes (_ 2)
             (let ((before omnigent-memory--enabled))
               (omnigent-integration-answering
                '((omnigent-memory-menu "t"))
                (omnigent-integration-press "?"))
               (omnigent-integration-memory-ready (current-buffer))
               (should-not (eq before omnigent-memory--enabled))
               (kill-buffer)
               (omnigent-integration-run-command #'omnigent-memory)
               (omnigent-integration-memory-ready (current-buffer))
               (should-not (eq before omnigent-memory--enabled))
               (should
                (eq
                 (eq omnigent-memory--enabled t)
                 (eq
                  t
                  (alist-get
                   'enabled
                   (omnigent-integration--get-json
                    "/v1/settings/managed-memory")))))))
           (should (eq initial omnigent-memory--enabled))))))))
