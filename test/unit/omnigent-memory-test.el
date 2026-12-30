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

(defmacro omnigent-memory-test--detail (entry &rest body)
  "Run BODY in a details buffer for ENTRY with requests answered by `respond'.
`respond' receives METHOD, PATH and DATA and returns (STATUS . BODY).
Requests are recorded in `requests'."
  (declare (indent 1))
  `(let ((omnigent-server-url "http://memory.test")
         (requests nil)
         buffer)
     (with-temp-buffer
       (setq omnigent-memory--server omnigent-server-url)
       (omnigent-memory--open ,entry)
       (setq buffer (current-buffer))
       (unwind-protect
           (cl-letf (((symbol-function 'omnigent-transport-request)
                      (lambda (method path callback &optional data)
                        (push (list method path data) requests)
                        (let ((reply (respond method path data)))
                          (funcall callback
                                   (car reply)
                                   (cdr reply))))))
             ,@body)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (set-buffer-modified-p nil))
           (kill-buffer buffer))))))

(ert-deftest omnigent-memory-conflict ()
  "Keep the draft when the agent changes a saved entry."
  (cl-flet
   ((respond
     (method _path _data)
     (should (equal method "GET"))
     '(200 (path . "/user/a") (content . "new"))))
   (omnigent-memory-test--detail '((path . "/user/a")
                                   (content . "old"))
     (erase-buffer)
     (insert "draft")
     (omnigent-memory-save)
     (should (buffer-live-p buffer))
     (should (equal (buffer-string) "draft"))
     (should-not buffer-read-only))))

(ert-deftest omnigent-memory-detail-summary ()
  "Show the path and description above the content, not inside it."
  (cl-flet
   ((respond (&rest _) (error "No request expected")))
   (omnigent-memory-test--detail '((path . "/user/a")
                                   (description . "Notes")
                                   (content . "Body"))
     (should (derived-mode-p 'omnigent-memory-detail-mode))
     (should (equal (buffer-string) "Body"))
     (let ((summary
            (overlay-get omnigent-memory--summary 'before-string)))
       (should (string-search "/user/a" summary))
       (should (string-search "Notes" summary))))))

(ert-deftest omnigent-memory-move ()
  "Write the note at its new path, then delete the old path."
  (let ((original '((path . "/user/a") (content . "old"))))
    (cl-flet
     ((respond
       (method path _data)
       (cond
        ((equal path (omnigent-memory--entry-url "/user/a"))
         (if (equal method "GET")
             (cons 200 original)
           '(204)))
        ((equal path (omnigent-memory--entry-url "/user/b"))
         '(404))
        (t
         '(200)))))
     (omnigent-memory-test--detail original
       (setq omnigent-memory--path "/user/b")
       (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
         (omnigent-memory-save))
       (should-not (buffer-live-p buffer))
       (let ((sent (seq-take (reverse requests) 4)))
         (should
          (equal (mapcar #'car sent) '("GET" "GET" "PUT" "DELETE")))
         (should
          (equal "/user/b" (alist-get 'path (nth 2 (nth 2 sent)))))
         (should
          (equal
           (omnigent-memory--entry-url "/user/a")
           (nth 1 (nth 3 sent)))))))))

(ert-deftest omnigent-memory-move-taken ()
  "Keep the draft when the new path already holds a note."
  (let ((original '((path . "/user/a") (content . "old"))))
    (cl-flet
     ((respond
       (_method path _data)
       (if (equal path (omnigent-memory--entry-url "/user/a"))
           (cons 200 original)
         '(200 (path . "/user/b")))))
     (omnigent-memory-test--detail original
       (setq omnigent-memory--path "/user/b")
       (cl-letf (((symbol-function 'yes-or-no-p) (lambda (_) t)))
         (omnigent-memory-save))
       (should (buffer-live-p buffer))
       (should (equal 2 (length requests)))))))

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
