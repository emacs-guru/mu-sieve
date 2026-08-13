;;; test-mu-sieve-integration.el --- Real mu4e integration -*- lexical-binding: t -*-

(require 'ert)
(require 'mu4e)
(require 'mu-sieve)

(defun mu-sieve-integration--environment (name)
  "Return required environment variable NAME or fail."
  (or (getenv name) (error "Missing %s" name)))

(defun mu-sieve-integration--wait (predicate description)
  "Wait until PREDICATE succeeds or fail with DESCRIPTION."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (unless (funcall predicate)
      (error "Timed out waiting for %s" description))))

(ert-deftest mu-sieve-integration-real-mu4e-review-and-lifecycle ()
  "Only explicit native mark execution may change the isolated Maildir."
  (let* ((plan (mu-sieve-integration--environment "MU_SIEVE_PLAN"))
         (plan-directory
          (mu-sieve-integration--environment "MU_SIEVE_PLAN_DIRECTORY"))
         (destination
          (mu-sieve-integration--environment "MU_SIEVE_DESTINATION"))
         (execute (equal (getenv "MU_SIEVE_EXECUTE") "1"))
         (mu4e-mu-binary
          (mu-sieve-integration--environment "MU_SIEVE_MU"))
         (mu4e-mu-home
          (mu-sieve-integration--environment "MU_SIEVE_MUHOME"))
         (mu4e-sent-folder "/Trash")
         (mu4e-drafts-folder "/Trash")
         (mu4e-trash-folder "/Trash")
         (mu4e-update-interval nil)
         (mu4e-confirm-quit nil)
         (mu4e-headers-leave-behavior 'apply)
         (mu-sieve-plan-directory plan-directory)
         (mu-sieve-label-prefix "integration")
         (mu-sieve-mu-program mu4e-mu-binary)
         (rows (plist-get (mu-sieve--read-plan plan) :rows)))
    (unwind-protect
        (progn
          (mu4e t)
          (mu-sieve-integration--wait (lambda () mu4e--started) "mu4e startup")
          (mu-sieve-review plan)
          (let ((headers (mu4e-get-headers-buffer)))
            (mu-sieve-integration--wait
             (lambda ()
               (and (buffer-live-p headers)
                    (buffer-local-value 'mu-sieve--reconciled headers)))
             "review reconciliation")
            (with-current-buffer headers
              (should (eq major-mode 'mu4e-headers-mode))
              (should (eq mu4e-headers-leave-behavior 'ignore))
              (should (= (mu4e-mark-marks-num) (length rows)))
              (maphash (lambda (_docid mark)
                         (should (eq (car mark) 'trash)))
                       mu4e--mark-map)
              (unless execute
                (should (eq (key-binding (kbd "g"))
                            #'mu-sieve-review-refresh))
                (call-interactively (key-binding (kbd "g")))
                (mu-sieve-integration--wait
                 (lambda () mu-sieve--reconciled)
                 "review refresh reconciliation")
                (should (= (mu4e-mark-marks-num) (length rows))))
              (when execute
                (should (eq (key-binding (kbd "x")) #'mu4e-mark-execute-all))
                (let ((current-prefix-arg '(4)))
                  (call-interactively (key-binding (kbd "x"))))
                (mu-sieve-integration--wait
                 (lambda ()
                   (cl-every (lambda (row)
                               (not (file-exists-p (plist-get row :path))))
                             rows))
                 "native mark execution"))
              (cl-letf (((symbol-function 'yes-or-no-p)
                         (lambda (&rest _) t)))
                (if (equal destination "completed")
                    (mu-sieve-complete)
                  (mu-sieve-dismiss)))))
          (should
           (file-exists-p
            (expand-file-name (file-name-nondirectory plan)
                              (expand-file-name destination plan-directory))))
          (princ (format "real-mu4e execute=%S destination=%s\n"
                         execute destination)))
      (when mu4e--started
        (mu4e--stop)))))

;;; test-mu-sieve-integration.el ends here
