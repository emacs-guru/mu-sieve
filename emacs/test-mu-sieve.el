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

(ert-deftest mu-sieve-review-installs-plan-state-and-local-header-field ()
  "Changing review setup away from the real headers buffer must fail this test."
  (mu-sieve-test--with-plan ((mu-sieve-test--row))
    (let ((headers (generate-new-buffer " *mu-sieve headers*"))
          query)
      (unwind-protect
          (cl-letf (((symbol-function 'mu4e-search)
                     (lambda (value) (setq query value)))
                    ((symbol-function 'mu4e-get-headers-buffer)
                     (lambda (&rest _) headers)))
            (let ((mu4e-headers-fields '((:subject . nil))))
              (mu-sieve-review file)
              (should (equal query "label:mu-sieve-run-20260812T030000Z-7f31"))
              (with-current-buffer headers
                (should (local-variable-p 'mu4e-headers-fields))
                (should (equal (assoc :mu-sieve mu4e-headers-fields) '(:mu-sieve . 4)))
                (should (equal mu-sieve--plan-file file))
                (should (equal mu-sieve--run-id mu-sieve-test--run-id))
                (should (hash-table-p mu-sieve--by-path))
                (should (hash-table-p mu-sieve--by-message-id)))))
        (kill-buffer headers)))))

;;; test-mu-sieve.el ends here
