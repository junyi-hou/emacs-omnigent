;;; omnigent-integration-host-login-test.el --- Host login journey -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'omnigent)
(require 'omnigent-integration-fixture)
(require 'omnigent-integration-steps)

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
         (omnigent-integration-answering
          `(("\\`Omnigent CLI username: \\'" .
             ,(lambda (_prompt initial)
                (ert-info
                 ("The username prompt offers the configured operator")
                 (should (equal initial "test-operator")))
                (push 'username prompts)
                "test-operator"))
            ("\\`Omnigent CLI password: \\'" .
             ,(lambda (_prompt _choices)
                (push 'password prompts)
                "test-password")))
          (cl-letf
              (((symbol-function 'omnigent--start) #'ignore)
               ((symbol-function 'pop-to-buffer)
                (lambda (&rest _)
                  (ert-info
                   ("Host login runs without displaying a terminal")
                   (ert-fail
                    "The CLI login terminal should stay hidden")))))
            (omnigent-connect omnigent-server-url)
            (setq terminal-name
                  (format "*Omnigent CLI Login %d*"
                          omnigent-transport--generation))
            (ert-info
             ("Registration closes its buffer after login")
             (omnigent-integration--wait
              (lambda () (not (get-buffer registration-name))) 10))
            (ert-info
             ("The host asks for credentials in the expected order")
             (should (equal prompts '(password username))))
            (with-temp-buffer
              (insert-file-contents calls)
              (ert-info
               ("The CLI receives the host login commands in order")
               (should
                (equal (buffer-string) "host\nlogin\nhost\n"))))
            (with-current-buffer (get-buffer terminal-name)
              (ert-info
               ("The login buffer stays hidden and contains no password")
               (should-not (get-buffer-window (current-buffer) t))
               (should-not
                (string-match-p "test-password" (buffer-string)))))))
       (dolist (name
                (delq nil (list terminal-name registration-name)))
         (when-let* ((buffer (get-buffer name)))
           (when-let* ((process (get-buffer-process buffer)))
             (delete-process process))
           (when (buffer-live-p buffer)
             (kill-buffer buffer))))))))

;;; omnigent-integration-host-login-test.el ends here
