;;; omnigent-memory-test.el --- Personal memory tests -*- lexical-binding: t; -*-
(require 'ert)
(require 'omnigent)

(ert-deftest omnigent-memory-paths ()
  "Complete standard and distinct repository prefixes across the list."
  (let ((omnigent-memory--repository "current")
        (omnigent-memory--entries
         '(((path . "/projects/other/testing"))
           ((path . "/projects/other/build"))
           ((path . "/custom/name")))))
    (should
     (equal
      (omnigent-memory--prefixes)
      '("/user/"
        "/feedback/"
        "/projects/current/"
        "/projects/other/")))))

(ert-deftest omnigent-memory-conflict ()
  "Keep the draft when the agent changes a saved entry."
  (with-temp-buffer
    (omnigent-memory-edit-mode)
    (setq
     omnigent-memory--original '((path . "/user/a") (content . "old"))
     omnigent-memory--server omnigent-server-url)
    (insert "draft")
    (cl-letf (((symbol-function 'omnigent-transport-request)
               (lambda (method _path callback &optional _data)
                 (should (equal method "GET"))
                 (funcall callback
                          200
                          '((path . "/user/a") (content . "new"))))))
      (omnigent-memory-save)
      (should (equal (buffer-string) "draft"))
      (should-not buffer-read-only))))

(ert-deftest omnigent-memory-pages ()
  "Follow the encoded token and keep entries from both pages."
  (with-temp-buffer
    (omnigent-memory-mode)
    (setq omnigent-memory--server omnigent-server-url)
    (let ((pages 0))
      (cl-letf (((symbol-function 'omnigent-transport-request)
                 (lambda (_method path callback &optional _data)
                   (cl-incf pages)
                   (if (= pages 1)
                       (funcall callback
                                200
                                '((entries . [((path . "/a"))])
                                  (next_page_token . "a+b")))
                     (should
                      (equal
                       path "/v1/memory/entries?page_token=a%2Bb"))
                     (funcall callback
                              200
                              '((entries . [((path . "/b"))])))))))
        (omnigent-memory--page)
        (should
         (equal
          (mapcar #'car tabulated-list-entries) '("/a" "/b")))))))
