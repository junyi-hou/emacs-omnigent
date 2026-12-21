;;; omnigent-integration-sleep-recovery-test.el --- Check REST recovery after sleep -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(defun omnigent-integration--proxy-output-p (proxy text)
  "Return non-nil when PROXY printed TEXT."
  (with-current-buffer (process-buffer proxy)
    (save-excursion
      (goto-char (point-min))
      (search-forward text nil t))))

(defun omnigent-integration--list-sessions ()
  "Send GET /v1/sessions and return a cell whose car becomes the status."
  (let ((cell (list :pending)))
    (omnigent-transport-request
     "GET"
     "/v1/sessions"
     (lambda (status _body) (setcar cell status)))
    cell))

(ert-deftest omnigent-integration-sleep-recovery ()
  "Recover REST requests without user action after sleep and network loss.
Before the sleep, keep-alive connections are open and one request is in
flight.  The network then goes silent, Emacs freezes, and the network
returns.  The in-flight request must fail, and a new request must succeed."
  (omnigent-integration-with-run
   run
   (let* ((server (omnigent-integration-run-server-url run))
          (root (locate-dominating-file default-directory "Makefile"))
          (python
           (expand-file-name ".tools/omnigent-mock/bin/python" root))
          (port
           (omnigent-integration--with-port-lock
            (lambda () (omnigent-integration--free-port python))))
          (proxy
           (start-process
            "omnigent-integration-proxy"
            (generate-new-buffer " *omnigent-integration-proxy*")
            python
            (expand-file-name
             "test/integration/omnigent-integration-proxy.py"
             root)
            (number-to-string port)
            (number-to-string
             (url-port (url-generic-parse-url server)))))
          (omnigent-server-url (format "http://127.0.0.1:%d" port))
          (omnigent-auth-token-function nil)
          (opens 0)
          updates)
     (unwind-protect
         (progn
           (ert-info
            ("The proxy is ready before the client connects")
            (omnigent-integration--wait
             (lambda ()
               (omnigent-integration--proxy-output-p proxy "READY"))))
           (setq updates
                 (omnigent-transport-start-session-updates
                  #'ignore #'ignore (lambda () (cl-incf opens))))
           (let ((before (omnigent-integration--list-sessions)))
             (ert-info
              ("One updates connection opens and the initial request succeeds")
              (omnigent-integration--wait
               (lambda () (and (= opens 1) (eql (car before) 200))))))
           (signal-process proxy 'SIGUSR1)
           (ert-info
            ("The proxy reports the simulated outage")
            (omnigent-integration--wait
             (lambda ()
               (omnigent-integration--proxy-output-p proxy "DOWN"))))
           (let ((in-flight (omnigent-integration--list-sessions)))
             ;; Freeze Emacs past the watchdog's scheduling-gap limit,
             ;; as a laptop sleep does.
             (call-process "sleep" nil nil nil "20")
             (signal-process proxy 'SIGUSR2)
             (ert-info
              ("Session updates reconnect after the outage")
              (omnigent-integration--wait (lambda () (> opens 1)) 15))
             (ert-info
              ("The interrupted request reports a transport error")
              (should (consp (car in-flight)))))
           (let ((after (omnigent-integration--list-sessions)))
             (ert-info
              ("A fresh HTTP request succeeds after recovery")
              (omnigent-integration--wait
               (lambda () (not (eq (car after) :pending))) 15)
              (should (eql (car after) 200)))))
       (when updates
         (omnigent-transport-stop-session-updates updates))
       (omnigent-transport-reset)
       (delete-process proxy)))))

;;; omnigent-integration-sleep-recovery-test.el ends here
