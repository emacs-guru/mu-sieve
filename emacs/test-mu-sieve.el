;;; test-mu-sieve.el --- Tests for mu-sieve -*- lexical-binding: t -*-

(require 'ert)
(require 'mu-sieve)

(defconst mu-sieve-test--run-id "20260812T030000Z-7f31")

(defun mu-sieve-test--row (&rest fields)
  (let ((row (copy-sequence '(:schema_version 1
                               :run_id "20260812T030000Z-7f31"
                               :message_id "<one@example.com>"
                               :path "/mail/one"
                               :subject "One"
                               :action "trash"
                               :reason "promotional campaign"
                               :source "llm"))))
    (while fields
      (setq row (plist-put row (pop fields) (pop fields))))
    row))

(defun mu-sieve-test--write-plan (&rest rows)
  (let ((file (make-temp-file "mu-sieve-" nil ".jsonl")))
    (with-temp-file file
      (dolist (row rows)
        (insert (json-serialize row) "\n")))
    file))

(defmacro mu-sieve-test--with-plan (rows &rest body)
  (declare (indent 1))
  `(let ((file (mu-sieve-test--write-plan ,@rows)))
     (unwind-protect
         (progn ,@body)
       (delete-file file))))

(ert-deftest mu-sieve-read-plan-indexes-valid-jsonl-by-path-and-message-id ()
  "Changing reader indexes or row preservation must fail this test."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row)
       (mu-sieve-test--row :path "/mail/two" :message_id "<two@example.com>"))
    (let ((plan (mu-sieve--read-plan file)))
      (should (equal (plist-get plan :run-id) mu-sieve-test--run-id))
      (should (= (length (plist-get plan :rows)) 2))
      (should (equal (plist-get (gethash "/mail/one" (plist-get plan :by-path)) :reason)
                     "promotional campaign"))
      (should (equal (plist-get (gethash "<two@example.com>" (plist-get plan :by-message-id)) :path)
                     "/mail/two")))))

(ert-deftest mu-sieve-read-plan-rejects-empty-plan ()
  "Removing the nonempty-plan check must fail this test."
  (let ((file (make-temp-file "mu-sieve-empty-" nil ".jsonl")))
    (unwind-protect
        (should-error (mu-sieve--read-plan file))
      (delete-file file))))

(ert-deftest mu-sieve-read-plan-rejects-malformed-json ()
  "Removing JSON parsing errors must fail this test."
  (let ((file (make-temp-file "mu-sieve-malformed-" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file (insert "{not json}\n"))
          (should-error (mu-sieve--read-plan file)))
      (delete-file file))))

(ert-deftest mu-sieve-read-plan-rejects-unsupported-schema ()
  "Accepting a schema other than v1 must fail this test."
  (mu-sieve-test--with-plan ((mu-sieve-test--row :schema_version 2))
    (should-error (mu-sieve--read-plan file))))

(ert-deftest mu-sieve-read-plan-rejects-mixed-run-ids ()
  "Dropping the same-run guard must fail this test."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row)
       (mu-sieve-test--row :path "/mail/two" :run_id "20260812T030001Z-7f31"))
    (should-error (mu-sieve--read-plan file))))

(ert-deftest mu-sieve-read-plan-rejects-invalid-actions-and-sources ()
  "Accepting values outside the schema enums must fail this test."
  (dolist (row (list (mu-sieve-test--row :action "delete")
                     (mu-sieve-test--row :source "model")))
    (mu-sieve-test--with-plan (row)
      (should-error (mu-sieve--read-plan file)))))

(ert-deftest mu-sieve-read-plan-rejects-missing-required-fields ()
  "Dropping required-field validation must fail this test."
  (let ((file (make-temp-file "mu-sieve-missing-" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (json-serialize '(:schema_version 1 :run_id "20260812T030000Z-7f31"
                                      :message_id "<one@example.com>" :path "/mail/one"
                                      :subject "One" :action "trash" :source "llm")) "\n"))
          (should-error (mu-sieve--read-plan file)))
      (delete-file file))))

(ert-deftest mu-sieve-read-plan-rejects-duplicate-paths ()
  "Replacing path uniqueness with message-ID uniqueness must fail this test."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row)
       (mu-sieve-test--row :message_id "<two@example.com>"))
    (should-error (mu-sieve--read-plan file))))

(ert-deftest mu-sieve-read-plan-rejects-relative-paths ()
  "Accepting relative paths must fail this test."
  (mu-sieve-test--with-plan ((mu-sieve-test--row :path "mail/one"))
    (should-error (mu-sieve--read-plan file))))

(ert-deftest mu-sieve-read-plan-allows-duplicate-nonempty-message-ids ()
  "Rejecting duplicate Message-IDs instead of duplicate paths must fail this test."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row)
       (mu-sieve-test--row :path "/mail/two"))
    (should (= (length (plist-get (mu-sieve--read-plan file) :rows)) 2))))

(ert-deftest mu-sieve-lookup-prefers-path-before-message-id ()
  "Changing lookup precedence to Message-ID must fail this test."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row :message_id "<same@example.com>" :reason "path decision")
       (mu-sieve-test--row :path "/mail/two" :message_id "<fallback@example.com>"
                           :action "keep" :source "cache" :reason "fallback decision"))
    (let ((plan (mu-sieve--read-plan file)))
      (with-temp-buffer
        (setq-local mu-sieve--by-path (plist-get plan :by-path))
        (setq-local mu-sieve--by-message-id (plist-get plan :by-message-id))
        (should (equal (plist-get (mu-sieve--lookup '(:path "/mail/one" :message-id "<fallback@example.com>")) :reason)
                       "path decision"))
        (should (equal (plist-get (mu-sieve--lookup '(:path "/mail/missing" :message-id "<fallback@example.com>")) :reason)
                       "fallback decision"))))))

(ert-deftest mu-sieve-header-value-renders-action-source-face-and-reason ()
  "Changing compact codes, faces, or reason tooltips must fail this test."
  (dolist (case '(("trash" "llm" "T:L" mu-sieve-trash-face)
                  ("keep" "cache" "K:C" mu-sieve-keep-face)
                  ("trash" "rule" "T:R" mu-sieve-trash-face)
                  ("keep" "error" "K:E" mu-sieve-error-face)))
    (pcase-let ((`(,action ,source ,text ,face) case))
      (mu-sieve-test--with-plan
          ((mu-sieve-test--row :action action :source source :reason "full reason"))
        (let ((plan (mu-sieve--read-plan file)))
          (with-temp-buffer
            (setq-local mu-sieve--by-path (plist-get plan :by-path))
            (setq-local mu-sieve--by-message-id (plist-get plan :by-message-id))
            (let ((value (mu-sieve--header-value '(:path "/mail/one" :message-id "<one@example.com>"))))
              (should (equal value text))
              (should (eq (get-text-property 0 'face value) face))
              (should (equal (get-text-property 0 'help-echo value) "full reason")))))))))

(ert-deftest mu-sieve-review-mode-binds-reason-command ()
  "Removing the review-buffer binding must fail this test."
  (should (eq (lookup-key mu-sieve-review-mode-map (kbd "C-c C-r"))
              #'mu-sieve-show-reason)))

(ert-deftest mu-sieve-review-mode-binds-quit-command ()
  "Removing the dedicated review quit binding must fail this test."
  (should (eq (lookup-key mu-sieve-review-mode-map (kbd "q"))
              #'mu-sieve-quit)))

(ert-deftest mu-sieve-review-mode-overrides-a-user-headers-quit-binding ()
  "Review-local `q' must win without changing the user's headers map."
  (let* ((competing (lambda () (interactive)))
         (mu4e-headers-mode-map (copy-keymap mu4e-headers-mode-map)))
    (define-key mu4e-headers-mode-map (kbd "q") competing)
    (with-temp-buffer
      (mu4e-headers-mode)
      (should (eq (key-binding (kbd "q")) competing))
      (mu-sieve-review-mode 1)
      (should (eq (key-binding (kbd "q")) #'mu-sieve-quit))
      (should (assq 'mu-sieve-review-mode minor-mode-overriding-map-alist))
      (mu-sieve-review-mode -1)
      (should (eq (key-binding (kbd "q")) competing)))
    (let ((buffer (generate-new-buffer " *mu-sieve keymap cleanup*")))
      (with-current-buffer buffer
        (mu4e-headers-mode)
        (mu-sieve-review-mode 1))
      (kill-buffer buffer))
    (should (eq (lookup-key mu4e-headers-mode-map (kbd "q")) competing))))

(ert-deftest mu-sieve-public-review-commands-match-the-documented-names ()
  "Removing compatibility for the documented commands must fail this test."
  (dolist (pair '((mu-sieve-review-show-reason . mu-sieve-show-reason)
                  (mu-sieve-review-complete . mu-sieve-complete)
                  (mu-sieve-review-dismiss . mu-sieve-dismiss)))
    (should (commandp (car pair)))
    (should (eq (indirect-function (car pair))
                (indirect-function (cdr pair))))))

(ert-deftest mu-sieve-review-column-width-is-a-public-option ()
  "Replacing the public column width with a literal must fail this test."
  (should (custom-variable-p 'mu-sieve-review-column-width)))

(ert-deftest mu-sieve-plan-directory-default-matches-xdg-state-layout ()
  "Changing the shared state-directory layout must fail this test."
  (dolist (case '(("/tmp/mu-sieve-state" . "/tmp/mu-sieve-state/mu-sieve/plans")
                  ("" . "/tmp/mu-sieve-home/.local/state/mu-sieve/plans")
                  (nil . "/tmp/mu-sieve-home/.local/state/mu-sieve/plans")))
    (let ((process-environment (copy-sequence process-environment)))
      (setenv "HOME" "/tmp/mu-sieve-home")
      (setenv "XDG_STATE_HOME" (car case))
      (should (equal (eval (car (get 'mu-sieve-plan-directory 'standard-value)))
                     (cdr case))))))

(ert-deftest mu-sieve-search-review-installs-local-state-field-and-hook ()
  "Dropping any buffer-local review setup must fail this test."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let ((headers (generate-new-buffer " *mu-sieve headers*"))
          (global-fields '((:subject . nil)))
          (global-hook '(ignore))
          (mu-sieve-review-column-width 7)
          query)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-search)
                     (lambda (value)
                       (setq query value)
                       (with-current-buffer headers
                         (mu4e-headers-mode))))
                    ((symbol-function 'mu4e-get-headers-buffer)
                     (lambda (&rest _) headers)))
            (let ((mu4e-headers-fields global-fields)
                  (mu4e-headers-found-hook global-hook)
                  (mu-sieve--review-buffer nil))
              (mu-sieve-review file)
              (should (equal query "label:mu-sieve-run-20260812T030000Z-7f31"))
              (should (equal mu4e-headers-fields global-fields))
              (should (memq #'mu-sieve--dispatch-headers-found
                            mu4e-headers-found-hook))
              (should (eq mu-sieve--review-buffer headers))
              (with-current-buffer headers
                (should (eq major-mode 'mu4e-headers-mode))
                (should (local-variable-p 'mu4e-headers-fields))
                (should (equal (assoc :mu-sieve mu4e-headers-fields) '(:mu-sieve . 7)))
                (should (local-variable-p 'mu4e-headers-leave-behavior))
                (should (eq mu4e-headers-leave-behavior 'ignore))
                (should (local-variable-p 'mu4e-headers-found-hook))
                (should (memq #'mu-sieve--headers-found mu4e-headers-found-hook))
                (should (equal mu-sieve--plan-file file))
                (should (equal mu-sieve--run-id mu-sieve-test--run-id))
                (should (hash-table-p mu-sieve--by-path))
                (should (hash-table-p mu-sieve--by-message-id))
                (should-not mu-sieve--reconciled)
                (dolist (variable '(mu-sieve--plan-file mu-sieve--run-id
                                    mu-sieve--by-path mu-sieve--by-message-id
                                    mu-sieve--reconciled))
                  (should (local-variable-p variable))))))
        (kill-buffer headers)))))

(ert-deftest mu-sieve-review-installs-state-before-a-synchronous-search-completes ()
  "A fast search must find review state and hooks before reporting results."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let* ((name mu-sieve--headers-buffer-name)
           (old (get-buffer name))
           (headers (or old (get-buffer-create name)))
           (messages '((:docid 1 :path "/mail/one"
                                 :message-id "<one@example.com>")))
           (mu4e-headers-found-hook nil)
           (mu4e-search-hook nil)
           marks)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-search)
                     (lambda (query)
                       (with-current-buffer (mu4e-get-headers-buffer nil t)
                         (mu4e-headers-mode))
                       (run-hook-with-args 'mu4e-search-hook query)
                       (with-current-buffer headers
                         (should (equal mu-sieve--plan-file file))
                         (should (memq #'mu-sieve--headers-found
                                       mu4e-headers-found-hook)))
                       (with-temp-buffer
                         (mu4e~headers-found-handler 1))))
                    ((symbol-function 'mu4e-headers-for-each)
                     (lambda (function)
                       (dolist (message messages) (funcall function message))))
                    ((symbol-function 'mu4e-get-trash-folder)
                     (lambda (_message) "/Trash"))
                    ((symbol-function 'mu4e-mark-at-point)
                     (lambda (mark target)
                       (push (list mark target (current-buffer)) marks)))
                    ((symbol-function 'mu4e~headers-docid-at-point) #'ignore)
                    ((symbol-function 'mu4e~header-line-format) #'ignore)
                    ((symbol-function 'mu4e-message) #'ignore))
            (let ((mu4e-headers-buffer-name-func nil)
                  (mu-sieve--review-buffer nil)
                  (mu-sieve--headers-buffer-name-func-active nil)
                  (mu-sieve--saved-headers-buffer-name-func nil))
              (mu-sieve-review file)
              (with-current-buffer headers
                (should mu-sieve--reconciled))
              (should (equal (nreverse marks) `((trash "/Trash" ,headers))))))
        (unless old (when (buffer-live-p headers) (kill-buffer headers)))))))

(ert-deftest mu-sieve-review-uses-dedicated-buffers-and-full-frame-layout ()
  "A review must not reuse ordinary mu4e buffers or its window layout."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let ((headers (generate-new-buffer " *mu-sieve dedicated headers*"))
          (saved-state (list :saved))
          headers-name
          deleted)
      (unwind-protect
          (cl-letf (((symbol-function 'window-state-get)
                     (lambda (&rest _) saved-state))
                    ((symbol-function 'delete-other-windows)
                     (lambda (&rest _) (setq deleted t)))
                    ((symbol-function 'mu4e-search)
                     (lambda (_query)
                       (setq headers-name
                             (funcall mu4e-headers-buffer-name-func))
                       (with-current-buffer headers (mu4e-headers-mode))))
                    ((symbol-function 'mu4e-get-headers-buffer)
                     (lambda (&rest _) headers)))
            (let ((mu-sieve--window-state nil)
                  (mu-sieve--review-buffer nil))
              (mu-sieve-review file)
              (should (equal headers-name "*mu-sieve-headers*"))
              (should deleted)
              (should (equal mu-sieve--window-state saved-state))
              (with-current-buffer headers
                (should (equal (funcall mu4e-view-buffer-name-func headers)
                               "*mu-sieve-view*"))
                (should (eq mu4e-split-view 'single-window)))))
        (kill-buffer headers)))))

(ert-deftest mu-sieve-quit-restores-layout-and-kills-only-dedicated-buffers ()
  "Quit must preserve ordinary mu4e buffers while tearing down a review."
  (let ((ordinary-headers (generate-new-buffer "*mu4e-headers*"))
        (ordinary-view (generate-new-buffer "*mu4e-view*"))
        (review-headers (generate-new-buffer "*mu-sieve-headers*"))
        (review-view (generate-new-buffer "*mu-sieve-view*"))
        restored)
    (unwind-protect
        (cl-letf (((symbol-function 'window-state-put)
                   (lambda (state &rest _) (setq restored state))))
          (let ((mu-sieve--window-state (list :saved)))
            (mu-sieve-quit)
            (should (equal restored '(:saved)))
            (should (buffer-live-p ordinary-headers))
            (should (buffer-live-p ordinary-view))
            (should-not (buffer-live-p review-headers))
            (should-not (buffer-live-p review-view))
            (should-not mu-sieve--window-state)))
      (dolist (buffer (list ordinary-headers ordinary-view
                            review-headers review-view))
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest mu-sieve-search-review-latest-selects-newest-pending-plan ()
  "Choosing an older pending plan must fail this test."
  (let* ((root (make-temp-file "mu-sieve-plans-" t))
         (pending (expand-file-name "pending" root))
         selected)
    (unwind-protect
        (progn
          (make-directory pending)
          (dolist (name '("20260812T025959Z-old.jsonl"
                          "20260812T030000Z-new.jsonl"))
            (write-region "" nil (expand-file-name name pending)))
          (cl-letf (((symbol-function 'mu-sieve-review)
                     (lambda (file) (setq selected file))))
            (let ((mu-sieve-plan-directory root))
              (mu-sieve-review-latest)))
          (should (equal selected
                         (expand-file-name "20260812T030000Z-new.jsonl" pending))))
      (delete-directory root t))))

(ert-deftest mu-sieve-search-review-latest-errors-without-pending-plans ()
  "Silently accepting an empty pending directory must fail this test."
  (let* ((root (make-temp-file "mu-sieve-plans-" t))
         (pending (expand-file-name "pending" root)))
    (unwind-protect
        (progn
          (make-directory pending)
          (let ((mu-sieve-plan-directory root))
            (should-error (mu-sieve-review-latest) :type 'user-error)))
      (delete-directory root t))))

(ert-deftest mu-sieve-search-found-callback-enters-the-review-buffer ()
  "Running the found hook outside the headers buffer must still pre-mark it."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let ((headers (generate-new-buffer " *mu-sieve callback headers*"))
          (unrelated (generate-new-buffer " *mu-sieve unrelated headers*"))
          (messages '((:docid 1 :path "/mail/one"
                                :message-id "<one@example.com>")))
          (mu4e-headers-found-hook nil)
          active-headers
          marks)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-search)
                     (lambda (_query)
                       (with-current-buffer headers
                         (mu4e-headers-mode))
                       (setq active-headers headers)))
                    ((symbol-function 'mu4e-get-headers-buffer)
                     (lambda (&rest _) active-headers))
                    ((symbol-function 'mu4e-headers-for-each)
                     (lambda (function)
                       (dolist (message messages)
                         (funcall function message))))
                    ((symbol-function 'mu4e-get-trash-folder)
                     (lambda (_message) "/Trash"))
                    ((symbol-function 'mu4e-mark-at-point)
                     (lambda (mark target)
                       (push (list mark target (current-buffer)) marks)))
                    ((symbol-function 'mu4e~headers-docid-at-point)
                     #'ignore)
                    ((symbol-function 'mu4e~header-line-format)
                     #'ignore)
                    ((symbol-function 'mu4e-message)
                     #'ignore))
            (mu-sieve-review file)
            ;; mu4e 1.12.15 calls the hook after leaving its headers-buffer
            ;; `with-current-buffer'.
            (with-current-buffer unrelated
              (mu4e-headers-mode))
            (setq active-headers unrelated)
            (with-temp-buffer
              (mu4e~headers-found-handler 1))
            (should-not marks)
            (with-current-buffer headers
              (should-not mu-sieve--reconciled))
            (setq active-headers headers)
            (with-temp-buffer
              (mu4e~headers-found-handler 1))
            (should (equal marks `((trash "/Trash" ,headers))))
            (should-not (memq #'mu-sieve--dispatch-headers-found
                              mu4e-headers-found-hook))
            (with-current-buffer headers
              (should mu-sieve--reconciled)
              (should-not (memq #'mu-sieve--headers-found
                                mu4e-headers-found-hook))))
        (kill-buffer headers)
        (kill-buffer unrelated)))))

(ert-deftest mu-sieve-search-keeps-the-dedicated-buffer-through-the-async-callback ()
  "An ordinary headers buffer must not steal a review's async result."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let* ((ordinary-name "*mu4e-headers*")
           (review-name mu-sieve--headers-buffer-name)
           (old-ordinary (get-buffer ordinary-name))
           (old-review (get-buffer review-name))
           (ordinary (or old-ordinary (get-buffer-create ordinary-name)))
           (review (or old-review (get-buffer-create review-name)))
           (messages '((:docid 1 :path "/mail/one"
                                 :message-id "<one@example.com>")))
           (mu4e-headers-found-hook nil)
           marks)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-search)
                     (lambda (_query)
                       (with-current-buffer (mu4e-get-headers-buffer nil t)
                         (mu4e-headers-mode))))
                    ((symbol-function 'mu4e-headers-for-each)
                     (lambda (function)
                       (dolist (message messages) (funcall function message))))
                    ((symbol-function 'mu4e-get-trash-folder)
                     (lambda (_message) "/Trash"))
                    ((symbol-function 'mu4e-mark-at-point)
                     (lambda (mark target)
                       (push (list mark target (current-buffer)) marks)))
                    ((symbol-function 'mu4e~headers-docid-at-point) #'ignore)
                    ((symbol-function 'mu4e~header-line-format) #'ignore)
                    ((symbol-function 'mu4e-message) #'ignore))
            (let ((mu4e-headers-buffer-name-func nil)
                  (mu-sieve--review-buffer nil))
              (with-current-buffer ordinary (mu4e-headers-mode))
              (mu-sieve-review file)
              (should (eq mu-sieve--review-buffer review))
              ;; The server calls this after `mu-sieve-review' has returned.
              (with-temp-buffer
                (mu4e~headers-found-handler 1))
              (should (equal (nreverse marks) `((trash "/Trash" ,review))))
              (with-current-buffer review
                (should mu-sieve--reconciled))))
        (unless old-ordinary (when (buffer-live-p ordinary) (kill-buffer ordinary)))
        (unless old-review (when (buffer-live-p review) (kill-buffer review)))))))

(defmacro mu-sieve-test--with-review-leave-probe (&rest body)
  "Run BODY in a real mu4e headers buffer while global leave applies marks."
  (declare (indent 0))
  `(mu-sieve-test--with-plan ((mu-sieve-test--row))
     (let ((headers (generate-new-buffer " *mu-sieve leave headers*"))
           (mu4e-headers-found-hook nil)
           (mu4e--search-last-query nil)
           (mu-sieve--review-buffer nil)
           (executions 0))
       (unwind-protect
           (cl-letf (((symbol-function 'mu4e--search-execute) #'ignore)
                     ((symbol-function 'mu4e-get-headers-buffer)
                      (lambda (&rest _) headers))
                     ((symbol-function 'mu4e-message-at-point) #'ignore)
                     ((symbol-function 'mu4e-mark-execute-all)
                      (lambda (&rest _) (setq executions (1+ executions)))))
             (with-current-buffer headers
               (mu4e-headers-mode))
             (let ((mu4e-headers-leave-behavior 'apply))
               ,@body))
         (mu-sieve--unregister-headers-found headers)
         (when (buffer-live-p headers)
           (with-current-buffer headers
             (setq-local mu4e-headers-leave-behavior 'ignore))
           (kill-buffer headers))))))

(ert-deftest mu-sieve-review-search-and-reopen-never-apply-existing-marks ()
  "Search and reopen must use mu4e's non-executing leave path."
  (mu-sieve-test--with-review-leave-probe
    (with-current-buffer headers
      (puthash 1 '(trash . "/Trash") mu4e--mark-map)
      (mu-sieve-review file)
      (should (zerop executions))
      (should (eq mu4e-headers-leave-behavior 'ignore))
      (puthash 2 '(trash . "/Trash") mu4e--mark-map)
      (mu-sieve-review file)
      (should (zerop executions)))))

(ert-deftest mu-sieve-review-refresh-never-applies-pending-marks ()
  "Review refresh must safely rebuild local state under global apply."
  (mu-sieve-test--with-review-leave-probe
    (cl-letf (((symbol-function 'mu4e--search-execute)
               (lambda (&rest _)
                 (with-current-buffer headers
                   (mu4e-headers-mode)))))
      (with-current-buffer headers
        (mu-sieve-review file)
        (puthash 1 '(trash . "/Trash") mu4e--mark-map)
        (should (eq (key-binding (kbd "g")) #'mu-sieve-review-refresh))
        (call-interactively (key-binding (kbd "g")))
        (should (zerop executions))
        (should mu-sieve-review-mode)
        (should (equal mu-sieve--plan-file file))
        (should (eq mu4e-headers-leave-behavior 'ignore))))))

(ert-deftest mu-sieve-review-kill-never-applies-pending-marks ()
  "Killing a review buffer must use mu4e's non-executing leave path."
  (mu-sieve-test--with-review-leave-probe
    (with-current-buffer headers
      (mu-sieve-review file)
      (puthash 1 '(trash . "/Trash") mu4e--mark-map)
      (kill-buffer headers))
    (should (zerop executions))))

(defun mu-sieve-test--run-headers-found (rows messages)
  "Run the headers-found hook for ROWS against stubbed MESSAGES.
Return its error, marks, reconciliation state, and hook state."
  (let ((plan-file (apply #'mu-sieve-test--write-plan rows))
        error
        marks)
    (unwind-protect
        (let ((plan (mu-sieve--read-plan plan-file)))
          (with-temp-buffer
            (setq-local mu-sieve--plan-file plan-file
                        mu-sieve--run-id (plist-get plan :run-id)
                        mu-sieve--by-path (plist-get plan :by-path)
                        mu-sieve--by-message-id (plist-get plan :by-message-id)
                        mu-sieve--reconciled nil)
            (add-hook 'mu4e-headers-found-hook #'mu-sieve--headers-found nil t)
            (cl-letf (((symbol-function 'mu4e-headers-for-each)
                       (lambda (function)
                         (dolist (message messages)
                           (funcall function message))))
                      ((symbol-function 'mu4e-get-trash-folder)
                       (lambda (message)
                         (concat "/Trash/" (number-to-string
                                             (plist-get message :docid)))))
                      ((symbol-function 'mu4e-mark-at-point)
                       (lambda (mark target)
                         (push (list mark target) marks)))
                      ((symbol-function 'mu4e-mark-execute-all)
                       (lambda (&rest _)
                         (ert-fail "mu-sieve must never execute marks"))))
              (condition-case condition
                  (run-hooks 'mu4e-headers-found-hook)
                (user-error (setq error condition)))
              (list :marks (nreverse marks)
                    :error error
                    :reconciled mu-sieve--reconciled
                    :hook-installed
                    (memq #'mu-sieve--headers-found mu4e-headers-found-hook)))))
      (delete-file plan-file))))

(ert-deftest mu-sieve-reconcile-waits-on-missing-extra-and-duplicate-paths ()
  "Non-exact results must remain pending without marks or an error."
  (let ((rows (list (mu-sieve-test--row)
                    (mu-sieve-test--row :path "/mail/two"
                                        :message_id "<two@example.com>"))))
    (dolist (messages '(((:docid 1 :path "/mail/one" :message-id "<one@example.com>"))
                        ((:docid 1 :path "/mail/one" :message-id "<one@example.com>")
                         (:docid 2 :path "/mail/two" :message-id "<two@example.com>")
                         (:docid 3 :path "/mail/extra" :message-id "<extra@example.com>"))
                        ((:docid 1 :path "/mail/one" :message-id "<one@example.com>")
                         (:docid 2 :path "/mail/one" :message-id "<one@example.com>"))))
      (let ((result (mu-sieve-test--run-headers-found rows messages)))
        (should-not (plist-get result :error))
        (should-not (plist-get result :marks))
        (should-not (plist-get result :reconciled))
        (should (plist-get result :hook-installed))))))

(ert-deftest mu-sieve-reconcile-does-not-use-message-id-to-admit-wrong-path ()
  "Using Message-ID fallback for reconciliation must fail this test."
  (let ((result
         (mu-sieve-test--run-headers-found
          (list (mu-sieve-test--row))
          '((:docid 1 :path "/mail/wrong" :message-id "<one@example.com>")))))
    (should-not (plist-get result :error))
    (should-not (plist-get result :marks))
    (should-not (plist-get result :reconciled))
    (should (plist-get result :hook-installed))))

(ert-deftest mu-sieve-premark-marks-only-nonerror-trash-and-removes-hook ()
  "Marking keep/error rows, executing marks, or reapplying must fail this test."
  (let* ((rows (list (mu-sieve-test--row)
                     (mu-sieve-test--row :path "/mail/two"
                                         :message_id "<two@example.com>"
                                         :action "keep")
                     (mu-sieve-test--row :path "/mail/three"
                                         :message_id "<three@example.com>"
                                         :source "error")))
         (messages '((:docid 1 :path "/mail/one" :message-id "<one@example.com>")
                     (:docid 2 :path "/mail/two" :message-id "<two@example.com>")
                     (:docid 3 :path "/mail/three" :message-id "<three@example.com>")))
         (result (mu-sieve-test--run-headers-found rows messages)))
    (should-not (plist-get result :error))
    (should (equal (plist-get result :marks) '((trash "/Trash/1"))))
    (should (plist-get result :reconciled))
    (should-not (plist-get result :hook-installed))))

(ert-deftest mu-sieve-reconcile-waits-through-an-incomplete-found-event ()
  "Only an exact result set may reconcile or remove a pending review."
  (mu-sieve-test--with-plan
      ((mu-sieve-test--row)
       (mu-sieve-test--row :path "/mail/two" :message_id "<two@example.com>"))
    (let* ((plan (mu-sieve--read-plan file))
           (headers (generate-new-buffer " *mu-sieve incomplete headers*"))
           (messages '((:docid 1 :path "/mail/one" :message-id "<one@example.com>")))
           (mu4e-headers-found-hook nil)
           (mu-sieve--review-buffer nil)
           marks)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-get-headers-buffer)
                     (lambda (&rest _) headers))
                    ((symbol-function 'mu4e-headers-for-each)
                     (lambda (function)
                       (dolist (message messages) (funcall function message))))
                    ((symbol-function 'mu4e-get-trash-folder)
                     (lambda (_message) "/Trash"))
                    ((symbol-function 'mu4e-mark-at-point)
                     (lambda (mark target)
                       (push (list mark target (current-buffer)) marks))))
            (with-current-buffer headers (mu4e-headers-mode))
            (mu-sieve--setup-review-buffer headers file plan)
            (run-hooks 'mu4e-headers-found-hook)
            (should (eq mu-sieve--review-buffer headers))
            (should-not marks)
            (with-current-buffer headers
              (should-not mu-sieve--reconciled)
              (should (memq #'mu-sieve--headers-found mu4e-headers-found-hook)))
            (setq messages
                  '((:docid 1 :path "/mail/one" :message-id "<one@example.com>")
                    (:docid 2 :path "/mail/two" :message-id "<two@example.com>")))
            (run-hooks 'mu4e-headers-found-hook)
            (should (equal (nreverse marks)
                           `((trash "/Trash" ,headers) (trash "/Trash" ,headers))))
            (with-current-buffer headers (should mu-sieve--reconciled))
            (should-not mu-sieve--review-buffer)
            (should-not (memq #'mu-sieve--dispatch-headers-found
                              mu4e-headers-found-hook)))
        (mu-sieve--unregister-headers-found headers)
        (when (buffer-live-p headers) (kill-buffer headers))))))

(defmacro mu-sieve-test--with-pending-plan (&rest body)
  "Run BODY with a current plan in a temporary pending directory."
  (declare (indent 0))
  `(let* ((root (make-temp-file "mu-sieve-plans-" t))
          (pending (expand-file-name "pending" root))
          (plan (expand-file-name "20260812T030000Z-7f31.jsonl" pending))
          (mu-sieve-plan-directory root))
     (unwind-protect
         (progn
           (make-directory pending)
           (make-directory (expand-file-name "completed" root))
           (make-directory (expand-file-name "dismissed" root))
           (write-region "" nil plan)
           (with-temp-buffer
             (setq-local mu-sieve--plan-file plan
                         mu-sieve--run-id mu-sieve-test--run-id)
             ,@body))
       (delete-directory root t))))

(ert-deftest mu-sieve-complete-requires-a-current-pending-plan ()
  "Missing or non-pending review state must not invoke mu."
  (let (called)
    (with-temp-buffer
      (cl-letf (((symbol-function 'process-file)
                 (lambda (&rest _) (setq called t))))
        (should-error (mu-sieve-complete) :type 'user-error)))
    (should-not called)))

(ert-deftest mu-sieve-complete-removes-only-current-labels-and-moves-plan ()
  "Changing label scope, executing marks, or skipping the move must fail this test."
  (mu-sieve-test--with-pending-plan
    (let ((mu4e-headers-leave-behavior 'apply)
          prompt arguments)
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (question) (setq prompt question) t))
                ((symbol-function 'process-file)
                 (lambda (_program _infile buffer _display &rest args)
                   (setq arguments args)
                   (with-current-buffer buffer (insert ""))
                   0))
                ((symbol-function 'mu4e-search-rerun)
                 (lambda ()
                   (ert-fail "lifecycle commands must not rerun the search")))
                ((symbol-function 'mu4e-mark-execute-all)
                 (lambda (&rest _)
                   (ert-fail "lifecycle commands must never execute marks"))))
        (mu-sieve-complete))
      (should (string-match-p "normal `x`" prompt))
      (should
       (equal arguments
              '("labels" "update" "label:mu-sieve-run-20260812T030000Z-7f31"
                "--labels=-mu-sieve-run-20260812T030000Z-7f31,-mu-sieve-run-20260812T030000Z-7f31-trash,-mu-sieve-run-20260812T030000Z-7f31-keep,-mu-sieve-run-20260812T030000Z-7f31-error")))
      (should-not (file-exists-p mu-sieve--plan-file))
      (should (file-exists-p
               (expand-file-name "completed/20260812T030000Z-7f31.jsonl"
                                 mu-sieve-plan-directory))))))

(ert-deftest mu-sieve-dismiss-removes-labels-and-moves-plan ()
  "Dismissing must use the same scoped cleanup without executing marks."
  (mu-sieve-test--with-pending-plan
    (let ((mu4e-headers-leave-behavior 'apply)
          arguments)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'process-file)
                 (lambda (_program _infile buffer _display &rest args)
                   (setq arguments args)
                   (with-current-buffer buffer (insert ""))
                   0))
                ((symbol-function 'mu4e-search-rerun)
                 (lambda ()
                   (ert-fail "lifecycle commands must not rerun the search")))
                ((symbol-function 'mu4e-mark-execute-all)
                 (lambda (&rest _)
                   (ert-fail "lifecycle commands must never execute marks"))))
        (mu-sieve-dismiss))
      (should (equal (car arguments) "labels"))
      (should (file-exists-p
               (expand-file-name "dismissed/20260812T030000Z-7f31.jsonl"
                                 mu-sieve-plan-directory))))))

(ert-deftest mu-sieve-dismiss-cleans-labels-through-a-running-mu4e-server ()
  "Spawning a locked second mu process instead of using mu4e must fail."
  (mu-sieve-test--with-pending-plan
    (let ((mu4e--started t)
          (mu4e--server-process 'live)
          (mu4e--server-buf "")
          (events '(((:docid 1 :labels ("mu-sieve-run-20260812T030000Z-7f31")) nil)
                    ((:docid 2 :labels ("mu-sieve-run-20260812T030000Z-7f31")) nil)
                    ((:docid 1 :labels nil) nil)
                    ((:docid 2 :labels nil) nil)))
          calls)
      (setq-local mu-sieve--reconciled t
                  mu-sieve--by-path (make-hash-table :test #'equal)
                  mu-sieve--docids (make-hash-table :test #'equal))
      (puthash "/mail/one" t mu-sieve--by-path)
      (puthash "/mail/two" t mu-sieve--by-path)
      (puthash "/mail/one" 1 mu-sieve--docids)
      (puthash "/mail/two" 2 mu-sieve--docids)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'process-live-p)
                 (lambda (process) (eq process 'live)))
                ((symbol-function 'mu4e--labels-update-server)
                 (lambda (docid labels)
                   (push (cons docid labels) calls)))
                ((symbol-function 'accept-process-output)
                 (lambda (&rest _)
                   (pcase-let ((`(,message ,is-move) (pop events)))
                     (funcall mu4e-update-func message is-move nil))))
                ((symbol-function 'process-file)
                 (lambda (&rest _)
                   (ert-fail "running mu4e owns the database lock"))))
        (mu-sieve-dismiss))
      (should-not events)
      (should
       (equal (nreverse calls)
              '((1 . "-mu-sieve-run-20260812T030000Z-7f31 -mu-sieve-run-20260812T030000Z-7f31-trash -mu-sieve-run-20260812T030000Z-7f31-keep -mu-sieve-run-20260812T030000Z-7f31-error")
                (2 . "-mu-sieve-run-20260812T030000Z-7f31 -mu-sieve-run-20260812T030000Z-7f31-trash -mu-sieve-run-20260812T030000Z-7f31-keep -mu-sieve-run-20260812T030000Z-7f31-error")))))))

(ert-deftest mu-sieve-complete-keeps-pending-plan-when-mu-fails ()
  "A failed native label removal must not move the plan."
  (mu-sieve-test--with-pending-plan
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'process-file)
               (lambda (_program _infile buffer _display &rest _)
                 (with-current-buffer buffer (insert "label update failed"))
                 1)))
      (should-error (mu-sieve-complete) :type 'user-error))
    (should (file-exists-p mu-sieve--plan-file))
    (should-not (file-exists-p
                 (expand-file-name "completed/20260812T030000Z-7f31.jsonl"
                                   mu-sieve-plan-directory)))))

(ert-deftest mu-sieve-complete-allows-benign-mu-output ()
  "Successful native output must not prevent completing the review."
  (mu-sieve-test--with-pending-plan
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'process-file)
               (lambda (_program _infile buffer _display &rest _)
                 (with-current-buffer buffer (insert "updated labels"))
                 0))
              ((symbol-function 'mu4e-search-rerun) #'ignore))
      (mu-sieve-complete))
    (should (file-exists-p
             (expand-file-name "completed/20260812T030000Z-7f31.jsonl"
                               mu-sieve-plan-directory)))))

(ert-deftest mu-sieve-complete-keeps-pending-plan-on-import-failure-diagnostic ()
  "The established failure marker must prevent a lifecycle move."
  (mu-sieve-test--with-pending-plan
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'process-file)
               (lambda (_program _infile buffer _display &rest _)
                 (with-current-buffer buffer (insert "IMPORT FAILED: label update"))
                 0)))
      (should-error (mu-sieve-complete) :type 'user-error))
    (should (file-exists-p mu-sieve--plan-file))))

(ert-deftest mu-sieve-complete-keeps-pending-plan-on-signal-status ()
  "A signal-description status must be a controlled lifecycle failure."
  (mu-sieve-test--with-pending-plan
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
              ((symbol-function 'process-file)
               (lambda (&rest _) "killed by signal")))
      (should-error (mu-sieve-complete) :type 'user-error))
    (should (file-exists-p mu-sieve--plan-file))))

(ert-deftest mu-sieve-dismiss-rejects-a-completed-plan-without-cleanup ()
  "Lifecycle commands must accept only the current pending plan path."
  (mu-sieve-test--with-pending-plan
    (let ((completed (expand-file-name "completed/20260812T030000Z-7f31.jsonl"
                                       mu-sieve-plan-directory))
          called)
      (rename-file mu-sieve--plan-file completed)
      (setq-local mu-sieve--plan-file completed)
      (cl-letf (((symbol-function 'process-file)
                 (lambda (&rest _) (setq called t))))
        (should-error (mu-sieve-dismiss) :type 'user-error))
      (should (file-exists-p completed))
      (should-not (file-exists-p
                   (expand-file-name "dismissed/20260812T030000Z-7f31.jsonl"
                                     mu-sieve-plan-directory)))
      (should-not called))))

(ert-deftest mu-sieve-dismiss-does-not-overwrite-an-existing-destination ()
  "A completed plan must not be replaced or have its labels cleaned again."
  (mu-sieve-test--with-pending-plan
    (let ((destination (expand-file-name "dismissed/20260812T030000Z-7f31.jsonl"
                                         mu-sieve-plan-directory))
          called)
      (write-region "original" nil destination)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'process-file)
                 (lambda (&rest _) (setq called t))))
        (should-error (mu-sieve-dismiss) :type 'user-error))
      (should (file-exists-p mu-sieve--plan-file))
      (should (equal (with-temp-buffer
                       (insert-file-contents destination)
                       (buffer-string))
                     "original"))
      (should-not called))))

(ert-deftest mu-sieve-quit-killing-a-review-buffer-leaves-plan-and-labels-alone ()
  "Buffer teardown is never an implicit lifecycle operation."
  (let* ((root (make-temp-file "mu-sieve-plans-" t))
         (pending (expand-file-name "pending" root))
         (plan (expand-file-name "20260812T030000Z-7f31.jsonl" pending))
         (mu-sieve-plan-directory root)
         (headers (generate-new-buffer " *mu-sieve quitting headers*"))
         called)
    (unwind-protect
        (progn
          (make-directory pending)
          (write-region "" nil plan)
          (with-current-buffer headers
            (setq-local mu-sieve--plan-file plan
                        mu-sieve--run-id mu-sieve-test--run-id))
          (cl-letf (((symbol-function 'process-file)
                     (lambda (&rest _) (setq called t))))
            (kill-buffer headers))
          (should (file-exists-p plan))
          (should-not called))
      (when (buffer-live-p headers) (kill-buffer headers))
      (delete-directory root t))))

;;; test-mu-sieve.el ends here
