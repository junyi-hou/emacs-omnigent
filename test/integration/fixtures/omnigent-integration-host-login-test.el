;;; omnigent-integration-host-login-test.el --- Host login journey -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)

(ert-deftest omnigent-integration-host-login ()
  "Prompt in the minibuffer after a host 403 and retry using the CLI login."
  (omnigent-integration-with-run
   run
   (let* ((root (omnigent-integration-run-root run))
          (omnigent-executable
           (expand-file-name "test-omnigent" root))
          (calls (expand-file-name "host-login-calls" root))
          (authenticated
           (expand-file-name "host-login-complete" root))
          (omnigent-auto-register-host t)
          (omnigent-server-url "https://host.example")
          (omnigent-username "test-operator")
          (registration-name
           (generate-new-buffer-name "*Omnigent Host Registration*"))
          terminal-name
          prompts)
     (with-temp-file omnigent-executable
       (insert
        "#!/bin/sh\n"
        "set -eu\n"
        "calls="
        (shell-quote-argument calls)
        "\n"
        "authenticated="
        (shell-quote-argument authenticated)
        "\n"
        "printf '%s\\n' \"$1\" >> \"$calls\"\n"
        "case \"$1\" in\n"
        "  host)\n"
        "    if [ ! -f \"$authenticated\" ]; then\n"
        "      echo 'Connection refused (HTTP 403): the server repeatedly rejected the host tunnel' >&2\n"
        "      exit 1\n"
        "    fi ;;\n"
        "  login)\n"
        "    test \"$2\" = -- && test \"$3\" = https://host.example || exit 2\n"
        "    test -t 0 && test -t 1 || exit 2\n"
        "    printf 'Username [admin]: '\n"
        "    IFS= read -r username\n"
        "    stty -echo\n"
        "    printf 'Password: '\n"
        "    IFS= read -r password\n"
        "    stty echo\n"
        "    test \"$username\" = test-operator && test \"$password\" = test-password || exit 2\n"
        "    touch \"$authenticated\" ;;\n"
        "  *) exit 2 ;;\n"
        "esac\n"))
     (set-file-modes omnigent-executable #o700)
     (unwind-protect
         (cl-letf (((symbol-function 'omnigent--start) #'ignore)
                   ((symbol-function 'read-string)
                    (lambda (prompt &optional initial &rest _)
                      (should
                       (equal prompt "Omnigent CLI username: "))
                      (should (equal initial "test-operator"))
                      (push 'username prompts)
                      "test-operator"))
                   ((symbol-function 'read-passwd)
                    (lambda (prompt &rest _)
                      (should
                       (equal prompt "Omnigent CLI password: "))
                      (push 'password prompts)
                      "test-password"))
                   ((symbol-function 'pop-to-buffer)
                    (lambda (&rest _)
                      (ert-fail
                       "The CLI login terminal should stay hidden"))))
           (omnigent-connect omnigent-server-url)
           (setq terminal-name
                 (format "*Omnigent CLI Login %d*"
                         omnigent-transport--generation))
           (omnigent-integration--wait
            (lambda () (not (get-buffer registration-name))) 10)
           (should (equal prompts '(password username)))
           (with-temp-buffer
             (insert-file-contents calls)
             (should (equal (buffer-string) "host\nlogin\nhost\n")))
           (with-current-buffer (get-buffer terminal-name)
             (should-not (get-buffer-window (current-buffer) t))
             (should-not
              (string-match-p "test-password" (buffer-string)))))
       (dolist (name
                (delq nil (list terminal-name registration-name)))
         (when-let* ((buffer (get-buffer name)))
           (when-let* ((process (get-buffer-process buffer)))
             (delete-process process))
           (when (buffer-live-p buffer)
             (kill-buffer buffer))))))))

;;; omnigent-integration-host-login-test.el ends here
