;;; rexel-sidebar-test.el --- Tests for rexel-sidebar -*- lexical-binding: t; -*-

;;; Commentary:

;; ERT tests for `rexel-sidebar', exercising public-API integration,
;; incremental server events, rendering, customization hooks, commands
;; and cleanup without requiring a live Rex server.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'rexel-sidebar)

(defmacro rexel-sidebar-test--with-clean-state (&rest body)
  "Run BODY with isolated `rexel-sidebar' state and tear it down afterwards."
  (declare (indent 0))
  `(let ((rexel-sidebar--hosts nil)
         (rexel-sidebar--data (make-hash-table :test #'equal))
         (rexel-sidebar--conn-state (make-hash-table :test #'equal))
         (rexel-sidebar--conn-errors (make-hash-table :test #'equal))
         (rexel-sidebar--collapsed (make-hash-table :test #'equal))
         (rexel-sidebar--active-block nil)
         (rexel-sidebar--attention-run nil)
         (rexel-sidebar--render-timer nil)
         (rexel-sidebar-icon-function nil)
         (rexel-sidebar-block-label-function nil)
         (rexel-sidebar-show-collapsed-status t)
         (rexel-sidebar-highlight-active-block t)
         (rexel-sidebar-disconnect-on-kill nil)
         (rexel-sidebar-view 'hosts)
         (rexel-sidebar-views nil)
         (rexel-sidebar-attention-functions nil)
         (rexel-sidebar-viewed-functions nil)
         (rexel-sidebar-done-seen-functions nil)
         (rexel-sidebar-session-filter-functions nil)
         (rexel-event-functions nil)
         (rexel-connection-functions nil)
         (ghostel-program-status-functions nil)
         (window-selection-change-functions nil))
     (unwind-protect
         (progn ,@body)
       (when-let* ((buf (get-buffer rexel-sidebar-buffer-name)))
         (kill-buffer buf))
       (rexel-sidebar--cleanup))))

(defun rexel-sidebar-test--make-view (label blocks)
  "Build a Rex view alist with session LABEL and terminal BLOCKS.
Each element of BLOCKS is (BID BLABEL) or (BID BLABEL TAB-ID TAB-LABEL)."
  `((label . ,label)
    (windows
     . ,(vconcat
         (mapcar (lambda (spec)
                   (pcase-let ((`(,bid ,blabel ,tid ,tlabel)
                                (list (nth 0 spec) (nth 1 spec)
                                      (or (nth 2 spec) (concat "win-" (nth 0 spec)))
                                      (nth 3 spec))))
                     `((window_id . ,tid)
                       (label . ,(or tlabel ""))
                       (focused_block_id . ,bid)
                       (layers
                        . [((kind . "tiled")
                            (state . "normal")
                            (blocks
                             . [((block_id . ,bid)
                                 (label . ,(or blabel ""))
                                 (creator_name . "com.superlogical.terminal"))]))]))))
                 blocks)))))

(ert-deftest rexel-sidebar-test-fetch-host-populates-sessions-views-and-processes ()
  "Fetching a host runs attach_all (scope all), session.view and terminal RPCs."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil))
           (view (rexel-sidebar-test--make-view "work" '(("blk-1" ""))))
           (scope nil))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) nil))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-request)
                 (lambda (_h method payload &optional cb)
                   (pcase method
                     ("session.attach_all"
                      (setq scope (alist-get 'event_scope payload))
                      (funcall cb '((sessions . [((session_id . "sid-1")
                                                  (label . "work"))]))
                               nil))
                     ("session.view"
                      (funcall cb view nil))
                     ("com.superlogical.terminal.process"
                      (funcall cb '((home . "/Users/me")
                                    (foreground . ((name . "fish")
                                                   (cwd . "/Users/me/proj"))))
                               nil))
                     ("com.superlogical.terminal.program_status"
                      (funcall cb '((records . [((id . "")
                                                 (state . "blocked")
                                                 (kind . "input")
                                                 (effective_app . "claude"))]))
                               nil)))))
                ((symbol-function 'ghostel-status-label)
                 (lambda (recs) (and recs " [status]"))))
        (rexel-sidebar--fetch-host nil)
        (rexel-sidebar--render)
        (should (equal scope "all"))
        (let ((txt (with-current-buffer rexel-sidebar-buffer-name
                     (buffer-string))))
          (should (string-search "local" txt))
          (should (string-search "work" txt))
          (should (string-search "detached" txt))
          (should (string-search "fish in ~/proj" txt))
          (let ((status-pos (string-search "[status]" txt))
                (fish-pos (string-search "fish" txt)))
            (should status-pos)
            (should (< status-pos fish-pos))))))))

(ert-deftest rexel-sidebar-test-connect-host-reuses-connected-and-handles-error ()
  "Connecting reuses an open host and handles dial errors without throwing."
  (rexel-sidebar-test--with-clean-state
    (let ((dialed nil)
          (fetched nil)
          (cb-called nil))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '("box")))
                ((symbol-function 'rexel-connect)
                 (lambda (&rest _) (setq dialed t)))
                ((symbol-function 'rexel-sidebar--fetch-host)
                 (lambda (h) (setq fetched h))))
        (rexel-sidebar--connect-host "box" (lambda () (setq cb-called t)))
        (should-not dialed)
        (should (equal fetched "box"))
        (should cb-called)))
    (let ((rendered nil))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () nil))
                ((symbol-function 'rexel-connect) #'ignore)
                ((symbol-function 'rexel-sidebar--schedule-render)
                 (lambda (&rest _) (setq rendered t))))
        (rexel-sidebar--connect-host "box")
        (should rendered)
        (should (eq (gethash "box" rexel-sidebar--conn-state) 'connecting))))
    (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () nil))
              ((symbol-function 'rexel-connect)
               (lambda (&rest _) (error "Connection refused"))))
      (should-not (rexel-sidebar--connect-host "dead"))
      (should-not (gethash "dead" rexel-sidebar--conn-state)))))

(ert-deftest rexel-sidebar-test-connection-lifecycle ()
  "Connection transitions update host list, status text and cache."
  (rexel-sidebar-test--with-clean-state
    (let ((connected nil)
          (fetched nil))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-connected-hosts)
                 (lambda () (and connected '("tramp"))))
                ((symbol-function 'rexel-sidebar--fetch-host)
                 (lambda (h) (push h fetched))))
        (setq connected t)
        (puthash "tramp" 'connecting rexel-sidebar--conn-state)
        (rexel-sidebar--on-connection "tramp" 'connected)
        (should (member "tramp" rexel-sidebar--hosts))
        (should-not (gethash "tramp" rexel-sidebar--conn-state))
        (should (equal fetched '("tramp")))
        (setq connected nil)
        (rexel-sidebar--server-data "tramp")
        (rexel-sidebar--on-connection "tramp" 'lost)
        (rexel-sidebar--render)
        (should (string-search "tramp  reconnecting..."
                               (with-current-buffer rexel-sidebar-buffer-name
                                 (buffer-string))))
        (rexel-sidebar--on-connection "tramp" 'closed)
        (should-not (gethash "tramp" rexel-sidebar--data))
        (should-not (gethash "tramp" rexel-sidebar--conn-state))
        (rexel-sidebar--render)
        (should (string-search "tramp  disconnected"
                               (with-current-buffer rexel-sidebar-buffer-name
                                 (buffer-string))))))))

(ert-deftest rexel-sidebar-test-incremental-events-and-bells ()
  "Server events update sessions, processes, statuses and unread bells."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '("box"))
          (rexel-sidebar--active-block "blk-active")
          (fetched nil)
          (rendered nil))
      (let ((data (rexel-sidebar--server-data "box")))
        (setf (rexel-sidebar--server-sessions data)
              '(("sid-1" . "one") ("sid-2" . "two"))))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-sidebar--fetch-host)
                 (lambda (_h) (push 'host fetched)))
                ((symbol-function 'rexel-sidebar--fetch-session)
                 (lambda (_h sid) (push sid fetched)))
                ((symbol-function 'rexel-sidebar--schedule-render)
                 (lambda (&rest _) (setq rendered t))))
        (rexel-sidebar--on-server-event "session_created" nil nil "box")
        (should (equal fetched '(host)))
        (setq fetched nil)
        (rexel-sidebar--on-server-event "session_view_changed" nil "sid-1" "box")
        (should (equal fetched '("sid-1")))
        (setq fetched nil)
        (rexel-sidebar--on-server-event "session_view_changed" nil "sid-new" "box")
        (should (equal fetched '(host)))
        ;; Process and program status updates happen with zero RPCs.
        (setq fetched nil)
        (rexel-sidebar--on-server-event
         "block_event"
         '((creator_name . "com.superlogical.terminal")
           (name . "process_changed")
           (block_id . "blk-1")
           (payload . ((home . "/Users/me")
                       (foreground . ((name . "python3")
                                      (cwd . "/Users/me/app"))))))
         "sid-1" "box")
        (should-not fetched)
        (should (gethash "blk-1" (rexel-sidebar--server-processes
                                  (gethash "box" rexel-sidebar--data))))
        (rexel-sidebar--on-server-event
         "block_event"
         '((creator_name . "com.superlogical.terminal")
           (name . "program_status_changed")
           (block_id . "blk-1")
           (payload . ((record . ((id . "")
                                  (state . "blocked")
                                  (kind . "question")
                                  (effective_app . "claude"))))))
         "sid-1" "box")
        (let ((entries (gethash "blk-1" (rexel-sidebar--server-statuses
                                         (gethash "box" rexel-sidebar--data)))))
          (should (equal (plist-get (cdr (assoc "" entries)) :app) "claude")))
        (rexel-sidebar--on-server-event
         "block_event"
         '((creator_name . "com.superlogical.terminal")
           (name . "program_status_removed")
           (block_id . "blk-1")
           (payload . ((ids . [""]))))
         "sid-1" "box")
        (should-not (gethash "blk-1" (rexel-sidebar--server-statuses
                                      (gethash "box" rexel-sidebar--data))))
        ;; Bell sets flag on inactive block, ignored on active block.
        (rexel-sidebar--on-server-event
         "block_event"
         '((creator_name . "com.superlogical.terminal")
           (name . "bell")
           (block_id . "blk-1"))
         "sid-1" "box")
        (rexel-sidebar--on-server-event
         "block_event"
         '((creator_name . "com.superlogical.terminal")
           (name . "bell")
           (block_id . "blk-active"))
         "sid-1" "box")
        (should (gethash "blk-1" (rexel-sidebar--server-bells
                                  (gethash "box" rexel-sidebar--data))))
        (should-not (gethash "blk-active" (rexel-sidebar--server-bells
                                           (gethash "box" rexel-sidebar--data))))
        ;; `block_closed' clears process, status and bell.
        (rexel-sidebar--on-server-event
         "block_closed" '((block_id . "blk-1")) "sid-1" "box")
        (should-not (gethash "blk-1" (rexel-sidebar--server-bells
                                      (gethash "box" rexel-sidebar--data))))
        (should (equal fetched '("sid-1")))
        (setq rendered nil)
        (rexel-sidebar--on-server-event "client_connected" nil "sid-1" "box")
        (should rendered)
        (setq fetched nil)
        (rexel-sidebar--on-server-event
         "session_destroyed" '((session_id . "sid-2")) nil "box")
        (should-not fetched)
        (should-not (assoc "sid-2" (rexel-sidebar--server-sessions
                                    (gethash "box" rexel-sidebar--data))))))))

(ert-deftest rexel-sidebar-test-render-collapse-rollup-and-customization ()
  "Rendering supports collapse-all, status roll-up, active face and hooks."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil "macmini"))
          (rexel-sidebar--active-block "blk-1")
          (rexel-sidebar-icon-function
           (lambda (kind _props)
             (pcase kind ('host "H ") ('session "S ") ('block "B "))))
          (rexel-sidebar-block-label-function
           (lambda (block _proc _live)
             (concat "custom:" (alist-get 'label block)
                     "  " (propertize "~/dir" 'face 'shadow))))
          (view (rexel-sidebar-test--make-view "proj" '(("blk-1" "shell")))))
      (let ((data (rexel-sidebar--server-data nil)))
        (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "proj")))
        (puthash "sid-1" view (rexel-sidebar--server-views data))
        (puthash "blk-1" '(("" :state blocked :kind question :app "claude"))
                 (rexel-sidebar--server-statuses data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'ghostel-status-label)
                 (lambda (recs) (and recs " [blocked]"))))
        (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
          (rexel-sidebar-mode)
          (should (eq revert-buffer-function #'rexel-sidebar--revert))
          (should (eq (key-binding (kbd "q")) #'quit-window))
          (should (eq (key-binding (kbd "g")) #'revert-buffer))
          (rexel-sidebar--render)
          (goto-char (point-min))
          (should (button-at (point)))
          (should (string-search "H local" (buffer-string)))
          (should (string-search "B [blocked] custom:shell" (buffer-string)))
          (should (string-search "H macmini  disconnected" (buffer-string)))
          ;; Active block uses `rexel-sidebar-block-active-face', while
          ;; explicit per-span faces from the label function are preserved.
          (let ((pos (string-search "custom:shell" (buffer-string)))
                (dir-pos (string-search "~/dir" (buffer-string))))
            (should (eq (get-text-property (1+ pos) 'face)
                        'rexel-sidebar-block-active-face))
            (should (eq (get-text-property (1+ dir-pos) 'face) 'shadow)))
          ;; Collapse all hides blocks and rolls up session status.
          (rexel-sidebar-toggle-collapse-all)
          (should-not (string-search "custom:shell" (buffer-string)))
          (should (string-search "S proj [blocked] ..." (buffer-string)))
          ;; Expand all restores blocks.
          (rexel-sidebar-toggle-collapse-all)
          (should (string-search "custom:shell" (buffer-string))))))))

(ert-deftest rexel-sidebar-test-activate-block-clears-bell-and-shows-block ()
  "Activating a block clears its bell and calls `rexel-show-block'."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '("box"))
          (shown nil))
      (let ((data (rexel-sidebar--server-data "box")))
        (setf (rexel-sidebar--server-sessions data) '(("sid-9" . "still-marsh")))
        (puthash "sid-9"
                 (rexel-sidebar-test--make-view "still-marsh" '(("blk-9" "app")))
                 (rexel-sidebar--server-views data))
        (puthash "blk-9" t (rexel-sidebar--server-bells data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '("box")))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) nil))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-show-block)
                 (lambda (host sid bid action)
                   (setq shown (list host sid bid action)))))
        (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
          (rexel-sidebar-mode)
          (rexel-sidebar--render)
          (goto-char (point-min))
          (rexel-sidebar-next)
          (rexel-sidebar-next)
          (rexel-sidebar-activate)
          (should-not (gethash "blk-9" (rexel-sidebar--server-bells
                                        (gethash "box" rexel-sidebar--data))))
          (should (equal shown (list "box" "sid-9" "blk-9"
                                     rexel-sidebar-block-display-action))))))))

(ert-deftest rexel-sidebar-test-new-session-tab-and-sync-layout ()
  "New session, new tab and sync-layout delegate to public APIs."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (connected t)
          (created nil)
          (shown nil)
          (synced nil))
      (let ((data (rexel-sidebar--server-data nil)))
        (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "alpha")))
        (puthash "sid-1"
                 (rexel-sidebar-test--make-view "alpha" '(("blk-1" "sh")))
                 (rexel-sidebar--server-views data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts)
                 (lambda () (and connected '(nil))))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-create-session)
                 (lambda (host label cb)
                   (setq created (list host label default-directory))
                   (funcall cb "sid-new" "blk-new")))
                ((symbol-function 'rexel-create-tab)
                 (lambda (host sid label cb)
                   (setq created (list host sid label))
                   (funcall cb sid "blk-tab")))
                ((symbol-function 'rexel-attach-session)
                 (lambda (host sid &optional display)
                   (setq synced (list host sid display))))
                ((symbol-function 'rexel-show-block)
                 (lambda (host sid bid action)
                   (setq shown (list host sid bid action)))))
        (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
          (rexel-sidebar-mode)
          (setq default-directory "/tmp/origin/")
          (rexel-sidebar--render)
          (goto-char (point-min))
          (rexel-sidebar-new-session "work")
          (should (equal created '(nil "work" "/tmp/origin/")))
          (should (equal shown (list nil "sid-new" "blk-new"
                                     rexel-sidebar-block-display-action)))
          (rexel-sidebar-next)
          (rexel-sidebar-new-tab)
          (should (equal created '(nil "sid-1" nil)))
          (should (equal shown (list nil "sid-1" "blk-tab"
                                     rexel-sidebar-block-display-action)))
          (rexel-sidebar-sync-layout)
          (should (equal synced '(nil "sid-1" layout)))
          (setq connected nil)
          (should-error (rexel-sidebar-new-tab) :type 'user-error))))))

(ert-deftest rexel-sidebar-test-attach-detach-rename-destroy-disconnect ()
  "Session and host commands delegate to public APIs."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (attached nil)
          (calls nil))
      (let ((data (rexel-sidebar--server-data nil)))
        (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "alpha")))
        (puthash "sid-1"
                 (rexel-sidebar-test--make-view "alpha" '(("blk-1" "sh")))
                 (rexel-sidebar--server-views data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) attached))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-block-buffers) (lambda () nil))
                ((symbol-function 'rexel-attach-session)
                 (lambda (h s) (push (list 'attach h s) calls)))
                ((symbol-function 'rexel-detach-session)
                 (lambda (h s) (push (list 'detach h s) calls)))
                ((symbol-function 'rexel-disconnect)
                 (lambda (h) (push (list 'disconnect h) calls)))
                ((symbol-function 'read-string) (lambda (&rest _) "beta"))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'rexel-request)
                 (lambda (h method payload &optional _cb)
                   (push (list 'req h method payload) calls))))
        (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
          (rexel-sidebar-mode)
          (rexel-sidebar--render)
          (goto-char (point-min))
          (rexel-sidebar-disconnect)
          (should (equal (car calls) '(disconnect nil)))
          (rexel-sidebar-next)
          (rexel-sidebar-attach)
          (should (equal (car calls) '(attach nil "sid-1")))
          (should-error (rexel-sidebar-detach) :type 'user-error)
          (setq attached t)
          (rexel-sidebar-detach)
          (should (equal (car calls) '(detach nil "sid-1")))
          (rexel-sidebar-rename-session)
          (should (equal (car calls)
                         '(req nil "session.set_label"
                               ((session_id . "sid-1") (label . "beta")))))
          (rexel-sidebar-destroy-session)
          (should (equal (car calls)
                         '(req nil "session.destroy"
                               ((session_id . "sid-1"))))))))))

(ert-deftest rexel-sidebar-test-move-tab-attached-and-detached ()
  "Moving a tab uses `rexel-move-tab' for live buffers and RPC for detached."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (buf (generate-new-buffer " *rex-move-test*"))
          (live-buf nil)
          (moved nil))
      (unwind-protect
          (progn
            (let ((data (rexel-sidebar--server-data nil)))
              (setf (rexel-sidebar--server-sessions data)
                    '(("sid-1" . "one") ("sid-2" . "two")))
              (puthash "sid-1"
                       (rexel-sidebar-test--make-view "one" '(("blk-1" "sh" "win-1")))
                       (rexel-sidebar--server-views data)))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                      ((symbol-function 'rexel-block-buffer) (lambda (_b) live-buf))
                      ((symbol-function 'rexel-host) (lambda (_b) nil))
                      ((symbol-function 'completing-read) (lambda (&rest _) "two"))
                      ((symbol-function 'rexel-move-tab)
                       (lambda (target) (setq moved (list 'live (current-buffer) target))))
                      ((symbol-function 'rexel-request)
                       (lambda (h m p &optional _cb) (setq moved (list 'rpc h m p)))))
              (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
                (rexel-sidebar-mode)
                (rexel-sidebar--render)
                (goto-char (point-min))
                (rexel-sidebar-next)
                (rexel-sidebar-next)
                (setq live-buf buf)
                (rexel-sidebar-move-tab)
                (should (equal moved (list 'live buf "sid-2")))
                (setq live-buf nil moved nil)
                (rexel-sidebar-move-tab)
                (should (equal moved
                               '(rpc nil "session.transfer_window"
                                     ((session_id . "sid-1")
                                      (window_id . "win-1")
                                      (target_session_id . "sid-2"))))))))
        (kill-buffer buf)))))

(ert-deftest rexel-sidebar-test-close-block-attached-and-detached ()
  "Closing uses `rexel-close-block' for live buffers and `block.close' else."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (buf (generate-new-buffer " *rex-close-test*"))
          (live-buf nil)
          (closed nil))
      (unwind-protect
          (progn
            (let ((data (rexel-sidebar--server-data nil)))
              (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "s")))
              (puthash "sid-1"
                       (rexel-sidebar-test--make-view "s" '(("blk-1" "sh")))
                       (rexel-sidebar--server-views data)))
            (cl-letf (((symbol-function 'rexel-connected-hosts)
                       (lambda () '(nil)))
                      ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                      ((symbol-function 'rexel-block-buffer)
                       (lambda (_b) live-buf))
                      ((symbol-function 'rexel-host) (lambda (_b) nil))
                      ((symbol-function 'rexel-close-block)
                       (lambda () (setq closed (list 'buffer (current-buffer)))))
                      ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                      ((symbol-function 'rexel-request)
                       (lambda (h m p &optional _cb)
                         (setq closed (list 'rpc h m p)))))
              (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
                (rexel-sidebar-mode)
                (rexel-sidebar--render)
                (goto-char (point-min))
                (rexel-sidebar-next)
                (rexel-sidebar-next)
                (setq live-buf buf)
                (rexel-sidebar-close-block)
                (should (equal closed (list 'buffer buf)))
                (setq live-buf nil closed nil)
                (rexel-sidebar-close-block)
                (should (equal closed
                               '(rpc nil "block.close"
                                     ((session_id . "sid-1")
                                      (block_id . "blk-1"))))))))
        (kill-buffer buf)))))

(ert-deftest rexel-sidebar-test-next-attention-ranking-and-cycling ()
  "Attention jump prioritizes blocked > error > done > bell and cycles."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (shown nil))
      (let ((data (rexel-sidebar--server-data nil)))
        (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
        (puthash "sid-1"
                 (rexel-sidebar-test--make-view
                  "work" '(("blk-bell" "b") ("blk-done" "d") ("blk-blk" "q")))
                 (rexel-sidebar--server-views data))
        (puthash "blk-bell" t (rexel-sidebar--server-bells data))
        (puthash "blk-done" '(("" :state done))
                 (rexel-sidebar--server-statuses data))
        (puthash "blk-blk" '(("" :state blocked :kind question))
                 (rexel-sidebar--server-statuses data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-block-id) (lambda (&optional _b) nil))
                ((symbol-function 'rexel-show-block)
                 (lambda (host sid bid _action)
                   (setq shown (list host sid bid)
                         rexel-sidebar--active-block bid))))
        ;; Most urgent (`blocked') comes first.
        (rexel-sidebar-next-attention)
        (should (equal shown '(nil "sid-1" "blk-blk")))
        ;; Next call advances to `done'.
        (rexel-sidebar-next-attention)
        (should (equal shown '(nil "sid-1" "blk-done")))
        ;; Next call advances to unread `bell' and clears it.
        (rexel-sidebar-next-attention)
        (should (equal shown '(nil "sid-1" "blk-bell")))
        (should-not (gethash "blk-bell" (rexel-sidebar--server-bells
                                         (gethash nil rexel-sidebar--data))))))))

(ert-deftest rexel-sidebar-test-auto-connect-modes ()
  "`rexel-sidebar-auto-connect' controls which hosts connect on revert."
  (let ((rexel-sidebar-auto-connect 'local))
    (should (rexel-sidebar--auto-connect-p nil))
    (should-not (rexel-sidebar--auto-connect-p "studio")))
  (let ((rexel-sidebar-auto-connect 'all))
    (should (rexel-sidebar--auto-connect-p nil))
    (should (rexel-sidebar--auto-connect-p "studio")))
  (let ((rexel-sidebar-auto-connect nil))
    (should-not (rexel-sidebar--auto-connect-p nil))
    (should-not (rexel-sidebar--auto-connect-p "studio")))
  (let ((rexel-sidebar-auto-connect '("studio")))
    (should-not (rexel-sidebar--auto-connect-p nil))
    (should (rexel-sidebar--auto-connect-p "studio"))))

(ert-deftest rexel-sidebar-test-buffer-local-cleanup ()
  "Killing `*Rex*' removes hooks, timers and cached snapshots."
  (rexel-sidebar-test--with-clean-state
    (let ((buf (get-buffer-create rexel-sidebar-buffer-name))
          (other (generate-new-buffer " *other*")))
      (rexel-sidebar--server-data nil)
      (puthash nil 'connecting rexel-sidebar--conn-state)
      (with-current-buffer buf
        (rexel-sidebar-mode)
        (should (local-variable-p 'kill-buffer-hook)))
      (should (memq #'rexel-sidebar--on-server-event rexel-event-functions))
      (should (memq #'rexel-sidebar--on-connection rexel-connection-functions))
      (should (memq #'rexel-sidebar--on-window-change
                    window-selection-change-functions))
      (kill-buffer other)
      (should (memq #'rexel-sidebar--on-server-event rexel-event-functions))
      (kill-buffer buf)
      (should-not (memq #'rexel-sidebar--on-server-event rexel-event-functions))
      (should-not (memq #'rexel-sidebar--on-connection rexel-connection-functions))
      (should-not (memq #'rexel-sidebar--on-window-change
                        window-selection-change-functions))
      (should (zerop (hash-table-count rexel-sidebar--data)))
      (should (zerop (hash-table-count rexel-sidebar--conn-state)))
      (should (zerop (hash-table-count rexel-sidebar--conn-errors)))
      (should-not rexel-sidebar--attention-run)
      (should-not rexel-sidebar--render-timer))))

(ert-deftest rexel-sidebar-test-connection-error-display-and-tooltip ()
  "Failed connects render an inline error and expose full text in `help-echo'."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '("dead"))
          (connected nil))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-connected-hosts)
                 (lambda () (and connected '("dead"))))
                ((symbol-function 'rexel-connect)
                 (lambda (&rest _) (error "Connection refused\ndetails here"))))
        (rexel-sidebar--connect-host "dead")
        (rexel-sidebar--render)
        (with-current-buffer rexel-sidebar-buffer-name
          (let* ((txt (buffer-string))
                 (err-pos (string-search "error: Connection refused" txt))
                 (btn (button-at (point-min))))
            (should err-pos)
            (should (eq (get-text-property (1+ err-pos) 'face)
                        'rexel-sidebar-error-face))
            (should (string-search "details here"
                                   (button-get btn 'help-echo)))))
        ;; Connecting clears the stored error.
        (setq connected t)
        (cl-letf (((symbol-function 'rexel-sidebar--fetch-host) #'ignore))
          (rexel-sidebar--on-connection "dead" 'connected))
        (should-not (gethash "dead" rexel-sidebar--conn-errors))))))

(ert-deftest rexel-sidebar-test-quiet-display-preserve-size-and-tooltips ()
  "Mode disables wrapping/line-numbers, preserves side size and adds tooltips."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (display-actions nil))
      (let ((data (rexel-sidebar--server-data nil)))
        (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
        (puthash "sid-1"
                 (rexel-sidebar-test--make-view "work" '(("blk-1" "shell")))
                 (rexel-sidebar--server-views data))
        (puthash "blk-1" '((home . "/Users/me")
                           (foreground . ((name . "claude")
                                          (cwd . "/Users/me/proj"))))
                 (rexel-sidebar--server-processes data))
        (puthash "blk-1" '(("" :state blocked :kind input :app "claude"
                            :msg "Approve bash"))
                 (rexel-sidebar--server-statuses data)))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'ghostel-status-label) (lambda (_) " [!]"))
                ((symbol-function 'pop-to-buffer)
                 (lambda (_buf action) (push action display-actions))))
        (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
          (rexel-sidebar-mode)
          (should-not cursor-in-non-selected-windows)
          (should truncate-lines)
          (should-not (bound-and-true-p display-line-numbers-mode))
          (should-not (bound-and-true-p visual-line-mode))
          (rexel-sidebar--render)
          (goto-char (point-min))
          (should (string-search "Host: local"
                                 (get-text-property (point) 'help-echo)))
          (rexel-sidebar-next)
          (should (string-search "Session: work"
                                 (get-text-property (point) 'help-echo)))
          (rexel-sidebar-next)
          (let ((echo (get-text-property (point) 'help-echo)))
            (should (string-search "claude in ~/proj" echo))
            (should (string-search "Directory: ~/proj" echo))
            (should (string-search "Approve bash" echo)))
          (let ((rexel-sidebar-side 'left))
            (rexel-sidebar--display (current-buffer)))
          (let ((rexel-sidebar-side 'bottom))
            (rexel-sidebar--display (current-buffer)))
          (should (equal (alist-get 'preserve-size (cdr (nth 1 display-actions)))
                         '(t . nil)))
          (should (equal (alist-get 'preserve-size (cdr (nth 0 display-actions)))
                         '(nil . t))))))))

(ert-deftest rexel-sidebar-test-multi-window-render-and-active-follow ()
  "Rendering preserves point per window and follows active block when unfocused."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (other (generate-new-buffer " *other-main*")))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (let ((data (rexel-sidebar--server-data nil)))
              (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "s1")))
              (puthash "sid-1"
                       (rexel-sidebar-test--make-view
                        "s1" '(("blk-1" "one") ("blk-2" "two")))
                       (rexel-sidebar--server-views data)))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                      ((symbol-function 'rexel-block-buffer) (lambda (_b) nil)))
              (let* ((buf (get-buffer-create rexel-sidebar-buffer-name))
                     (win1 (selected-window))
                     (win2 (split-window-below)))
                (with-current-buffer buf
                  (rexel-sidebar-mode)
                  (rexel-sidebar--render))
                (set-window-buffer win1 buf)
                (set-window-buffer win2 buf)
                (with-current-buffer buf
                  (set-window-point win1 (rexel-sidebar--find-block-pos "blk-1"))
                  (set-window-point win2 (rexel-sidebar--find-block-pos "blk-2")))
                (select-window win1)
                ;; Insert a new session above so line positions shift.
                (let ((data (rexel-sidebar--server-data nil)))
                  (setf (rexel-sidebar--server-sessions data)
                        '(("sid-0" . "zero") ("sid-1" . "s1")))
                  (puthash "sid-0"
                           (rexel-sidebar-test--make-view "zero" '(("blk-0" "z")))
                           (rexel-sidebar--server-views data)))
                (rexel-sidebar--render)
                (with-current-buffer buf
                  (should (equal (plist-get (get-text-property (window-point win1)
                                                               'rexel-sidebar-item)
                                            :bid)
                                 "blk-1"))
                  (should (equal (plist-get (get-text-property (window-point win2)
                                                               'rexel-sidebar-item)
                                            :bid)
                                 "blk-2")))
                ;; When focus leaves the sidebar and active block changes,
                ;; the unselected sidebar window follows the active block.
                (set-window-buffer win2 other)
                (select-window win2)
                (setq rexel-sidebar--active-block "blk-2")
                (rexel-sidebar--render)
                (with-current-buffer buf
                  (should (equal (plist-get (get-text-property (window-point win1)
                                                               'rexel-sidebar-item)
                                            :bid)
                                 "blk-2"))))))
        (kill-buffer other)))))

(ert-deftest rexel-sidebar-test-peek-split-toggle-focus-and-help ()
  "Peek, split, toggle-focus and help behave as documented."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (live-buf (generate-new-buffer " *rex-live*"))
          (other-buf (generate-new-buffer " *work*"))
          (displayed nil)
          (shown nil))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (let ((data (rexel-sidebar--server-data nil)))
              (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "s")))
              (puthash "sid-1"
                       (rexel-sidebar-test--make-view "s" '(("blk-1" "sh")))
                       (rexel-sidebar--server-views data))
              (puthash "blk-1" t (rexel-sidebar--server-bells data)))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                      ((symbol-function 'rexel-block-buffer)
                       (lambda (_b) live-buf))
                      ((symbol-function 'rexel-host) (lambda (_b) nil))
                      ((symbol-function 'display-buffer)
                       (lambda (buf action)
                         (setq displayed (list buf action))
                         (selected-window)))
                      ((symbol-function 'rexel-show-block)
                       (lambda (host sid bid action)
                         (setq shown (list host sid bid action)))))
              (let* ((main-win (selected-window))
                     (side-win (split-window-below))
                     (buf (get-buffer-create rexel-sidebar-buffer-name)))
                (set-window-buffer main-win other-buf)
                (set-window-buffer side-win buf)
                (select-window side-win)
                (rexel-sidebar-mode)
                (rexel-sidebar--render)
                (goto-char (rexel-sidebar--find-block-pos "blk-1"))
                ;; Peek live block stays in sidebar and clears bell.
                (rexel-sidebar-peek)
                (should (eq (selected-window) side-win))
                (should (equal displayed
                               (list live-buf rexel-sidebar-block-display-action)))
                (should-not (gethash "blk-1" (rexel-sidebar--server-bells
                                              (gethash nil rexel-sidebar--data))))
                ;; Split delegates to `rexel-show-block' with split display action.
                (rexel-sidebar-split)
                (should (equal shown
                               (list nil "sid-1" "blk-1"
                                     (cons #'rexel-sidebar--display-in-split nil))))
                ;; Toggle focus switches from sidebar to main window.
                (rexel-sidebar-toggle-focus)
                (should (eq (selected-window) main-win))
                ;; Help lists sidebar bindings dynamically.
                (select-window side-win)
                (rexel-sidebar-help)
                (with-current-buffer "*Help*"
                  (let ((txt (buffer-string)))
                    (should (string-search "SPC" txt))
                    (should (string-search "s" txt))
                    (should (string-search "?" txt))
                    (should (string-search "!" txt)))))))
        (kill-buffer live-buf)
        (kill-buffer other-buf)))))

(ert-deftest rexel-sidebar-test-attention-seen-done-age-and-return ()
  "Attention tracks unread `done', sorts oldest first and returns to origin."
  (rexel-sidebar-test--with-clean-state
    (let ((rexel-sidebar--hosts '(nil))
          (origin (generate-new-buffer " *origin-code*"))
          (shown nil)
          (msgs nil))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (switch-to-buffer origin)
            (let ((data (rexel-sidebar--server-data nil)))
              (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
              (puthash "sid-1"
                       (rexel-sidebar-test--make-view
                        "work" '(("blk-new" "newer") ("blk-old" "older")))
                       (rexel-sidebar--server-views data))
              (puthash "blk-new" '(("" :state done))
                       (rexel-sidebar--server-statuses data))
              (puthash "blk-old" '(("" :state done))
                       (rexel-sidebar--server-statuses data))
              ;; Older waiting timestamp must be visited before newer.
              (puthash "blk-new" '(done . 200.0)
                       (rexel-sidebar--server-status-times data))
              (puthash "blk-old" '(done . 100.0)
                       (rexel-sidebar--server-status-times data)))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                      ((symbol-function 'rexel-block-id) (lambda (&optional _b) nil))
                      ((symbol-function 'rexel-show-block)
                       (lambda (host sid bid _action)
                         (setq shown (list host sid bid)
                               rexel-sidebar--active-block bid)))
                      ((symbol-function 'message)
                       (lambda (fmt &rest args)
                         (push (apply #'format fmt args) msgs))))
              ;; 1. Visits oldest unread `done' first and marks it seen.
              (rexel-sidebar-next-attention)
              (should (equal shown '(nil "sid-1" "blk-old")))
              (should (string-search "older: done (1 more waiting)" (car msgs)))
              (should (rexel-sidebar--block-done-seen-p nil "blk-old"))
              ;; 2. Visits newer unread `done' and marks it seen.
              (rexel-sidebar-next-attention)
              (should (equal shown '(nil "sid-1" "blk-new")))
              (should (string-search "newer: done" (car msgs)))
              (should-not (rexel-sidebar--attention-blocks))
              ;; 3. Next call offers to return to origin.
              (rexel-sidebar-next-attention)
              (should (string-search "returns to  *origin-code*" (car msgs)))
              ;; 4. Following call restores origin and ends the run.
              (rexel-sidebar-next-attention)
              (should (string-search "Returned to  *origin-code*" (car msgs)))
              (should-not rexel-sidebar--attention-run)
              ;; 5. With no active run and no waiting blocks, signal user-error.
              (should-error (rexel-sidebar-next-attention) :type 'user-error)
              ;; 6. Leaving `done' and re-entering makes it unread again.
              (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
                (rexel-sidebar-mode))
              (rexel-sidebar--on-server-event
               "block_event"
               '((creator_name . "com.superlogical.terminal")
                 (name . "program_status_changed")
                 (block_id . "blk-old")
                 (payload . ((record . ((id . "") (state . "running"))))))
               "sid-1" nil)
              (should-not (rexel-sidebar--block-done-seen-p nil "blk-old"))
              (rexel-sidebar--on-server-event
               "block_event"
               '((creator_name . "com.superlogical.terminal")
                 (name . "program_status_changed")
                 (block_id . "blk-old")
                 (payload . ((record . ((id . "") (state . "done"))))))
               "sid-1" nil)
              (should (equal (rexel-sidebar--attention-blocks)
                             '((nil "sid-1" "blk-old"))))))
        (kill-buffer origin)))))

(ert-deftest rexel-sidebar-test-unload-function ()
  "`rexel-sidebar-unload-function' kills `*Rex*' and cleans up hooks."
  (rexel-sidebar-test--with-clean-state
    (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
      (rexel-sidebar-mode))
    (should-not (rexel-sidebar-unload-function))
    (should-not (get-buffer rexel-sidebar-buffer-name))
    (should-not (memq #'rexel-sidebar--on-server-event rexel-event-functions))
    (should-not (memq #'rexel-sidebar--on-program-status
                      ghostel-program-status-functions))))

(ert-deftest rexel-sidebar-test-migrate-legacy-server-struct ()
  "Hot-reloading upgrades legacy 5-slot server structs without losing data."
  (rexel-sidebar-test--with-clean-state
    (let* ((views (make-hash-table :test #'equal))
           (procs (make-hash-table :test #'equal))
           (statuses (make-hash-table :test #'equal))
           (bells (make-hash-table :test #'equal))
           (legacy (record 'rexel-sidebar--server
                           '(("sid-1" . "work")) views procs statuses bells)))
      (puthash "blk-1" t bells)
      (puthash nil legacy rexel-sidebar--data)
      (rexel-sidebar--migrate-data)
      (let ((upgraded (gethash nil rexel-sidebar--data)))
        (should (= (length upgraded) rexel-sidebar--server-length))
        (should (equal (rexel-sidebar--server-sessions upgraded)
                       '(("sid-1" . "work"))))
        (should (eq (rexel-sidebar--server-views upgraded) views))
        (should (gethash "blk-1" (rexel-sidebar--server-bells upgraded)))
        (should (hash-table-p (rexel-sidebar--server-seen-done upgraded)))
        (should (hash-table-p (rexel-sidebar--server-status-times upgraded)))))))

(ert-deftest rexel-sidebar-test-migrate-legacy-block-display-action ()
  "Hot-reloading upgrades the legacy block display action unless customized."
  (rexel-sidebar-test--with-clean-state
    (let ((legacy '(display-buffer-use-some-window (inhibit-same-window . t)))
          (orig-saved (get 'rexel-sidebar-block-display-action 'saved-value))
          (orig-custom (get 'rexel-sidebar-block-display-action 'customized-value))
          (orig-theme (get 'rexel-sidebar-block-display-action 'theme-value)))
      (unwind-protect
          (progn
            (put 'rexel-sidebar-block-display-action 'saved-value nil)
            (put 'rexel-sidebar-block-display-action 'customized-value nil)
            (put 'rexel-sidebar-block-display-action 'theme-value nil)
            (let ((rexel-sidebar-block-display-action legacy))
              (rexel-sidebar--migrate-on-reload)
              (should (equal rexel-sidebar-block-display-action
                             '(rexel-sidebar--display-in-main-window))))
            ;; Respect explicit user customizations saved via Customize.
            (put 'rexel-sidebar-block-display-action 'saved-value (list legacy))
            (let ((rexel-sidebar-block-display-action legacy))
              (rexel-sidebar--migrate-on-reload)
              (should (equal rexel-sidebar-block-display-action legacy)))
            ;; Never overwrite a different custom action.
            (put 'rexel-sidebar-block-display-action 'saved-value nil)
            (let ((rexel-sidebar-block-display-action '(display-buffer-same-window)))
              (rexel-sidebar--migrate-on-reload)
              (should (equal rexel-sidebar-block-display-action
                             '(display-buffer-same-window)))))
        (put 'rexel-sidebar-block-display-action 'saved-value orig-saved)
        (put 'rexel-sidebar-block-display-action 'customized-value orig-custom)
        (put 'rexel-sidebar-block-display-action 'theme-value orig-theme)))))

(ert-deftest rexel-sidebar-test-custom-views-and-external-blocks ()
  "Custom views group known and external blocks, handle actions and fall back."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil "macmini" "offline-box"))
           (data (rexel-sidebar--server-data nil))
           (activated nil)
           (viewed nil))
      (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
      (puthash "sid-1"
               (rexel-sidebar-test--make-view "work" '(("blk-local" "shell")))
               (rexel-sidebar--server-views data))
      (setq rexel-sidebar-viewed-functions
            (list (lambda (h b) (push (cons h b) viewed))))
      (setq rexel-sidebar-views
            `((projects
               :name "Projects"
               :groups
               ,(lambda (blocks)
                  (list
                   (list :id 'problem
                         :label (propertize "backend offline" 'face 'error))
                   (list :id "proj-a"
                         :label "rex-hub"
                         :annotation "  1 task"
                         :items
                         (list
                          (append (car blocks) '(:suffix "  local"))
                          (list :host "macmini"
                                :sid "sid-remote"
                                :bid "blk-remote"
                                :label "Review a very long protocol specification title"
                                :suffix "  macmini"
                                :process '((foreground . ((name . "claude"))))
                                :statuses '(("" . (:state done :app "claude")))
                                :activate (lambda (action)
                                            (push action activated))))))))))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'ghostel-status-label)
                 (lambda (recs) (and recs " [done]"))))
        (with-current-buffer rexel-sidebar-buffer-name
          ;; Cycle from hosts -> projects.
          (call-interactively #'rexel-sidebar-switch-view)
          (should (eq rexel-sidebar-view 'projects))
          (should (equal mode-name "Rex[Projects]"))
          (let ((txt (buffer-string)))
            ;; Empty-items group renders without chevron and preserves custom face.
            (should (string-search "backend offline\n" txt))
            (should-not (string-search "▾ backend offline" txt))
            ;; Leading spaces in :annotation and :suffix are not doubled.
            (should (string-search "rex-hub  1 task" txt))
            (should-not (string-search "rex-hub    1 task" txt))
            ;; Long label is truncated so trailing host suffix stays visible.
            (should (string-search "…  macmini" txt))
            ;; Missing :layer on external row must not show "(floating)".
            (should-not (string-search "(floating)" txt))
            ;; macmini is covered by external item, offline-box appears in footer.
            (should-not (string-search "macmini  disconnected" txt))
            (should (string-search "offline-box  disconnected" txt)))
          ;; Activate, peek and split pass display-buffer ACTION to :activate.
          (goto-char (point-min))
          (search-forward "macmini")
          (beginning-of-line)
          (rexel-sidebar-activate)
          (should (equal (car activated) rexel-sidebar-block-display-action))
          (should (equal (car viewed) '("macmini" . "blk-remote")))
          (rexel-sidebar-split)
          (should (equal (car activated)
                         (cons #'rexel-sidebar--display-in-split nil)))
          (rexel-sidebar-peek)
          (should (functionp (caar activated)))
          ;; Destroy session is disabled in grouped views; external close fails.
          (should-error (rexel-sidebar-destroy-session) :type 'user-error)
          (should-error (rexel-sidebar-close-block) :type 'user-error)
          ;; TAB on block collapses its group; S-TAB expands it back.
          (rexel-sidebar-toggle-collapse)
          (should-not (string-search "macmini" (buffer-string)))
          (rexel-sidebar-toggle-collapse-all)
          (should (string-search "macmini" (buffer-string)))
          ;; Group heading rejects N and D.
          (goto-char (point-min))
          (should-error (rexel-sidebar-new-session) :type 'user-error)
          (should-error (rexel-sidebar-disconnect) :type 'user-error)
          ;; Provider error falls back to hosts without blanking the buffer.
          (setq rexel-sidebar-views
                `((projects :name "Broken"
                            :groups ,(lambda (_blocks) (error "boom")))))
          (rexel-sidebar--render)
          (should (equal mode-name "Rex"))
          (should (string-search "local" (buffer-string))))))))

(ert-deftest rexel-sidebar-test-session-filter-and-refresh ()
  "Session filter hooks omit matching sessions in hosts view without hiding host."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil))
           (data (rexel-sidebar--server-data nil))
           (seen-items nil))
      (setf (rexel-sidebar--server-sessions data)
            '(("sid-hub" . "rex-hub") ("sid-work" . "work")))
      (setq rexel-sidebar-session-filter-functions
            (list (lambda (item)
                    (push item seen-items)
                    (not (equal (plist-get item :sid) "sid-hub")))))
      (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
        (rexel-sidebar-mode))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-attached-p)
                 (lambda (_h s) (equal s "sid-work")))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil)))
        (rexel-sidebar--render)
        (let ((txt (with-current-buffer rexel-sidebar-buffer-name
                     (buffer-string))))
          (should-not (string-search "rex-hub" txt))
          (should (string-search "work" txt))
          (should (seq-some (lambda (it)
                              (and (equal (plist-get it :sid) "sid-hub")
                                   (equal (plist-get it :label) "rex-hub")
                                   (not (plist-get it :attached))))
                            seen-items)))
        ;; `rexel-sidebar-refresh' schedules the debounced render timer.
        (setq rexel-sidebar--render-timer nil)
        (rexel-sidebar-refresh)
        (should (timerp rexel-sidebar--render-timer))))))

(ert-deftest rexel-sidebar-test-done-seen-and-viewed-hooks ()
  "Done-seen hook suppresses stale unread done; viewed hook fires even on error."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil))
           (data (rexel-sidebar--server-data nil))
           (hub-seen (make-hash-table :test #'equal))
           (viewed nil))
      (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
      (puthash "sid-1"
               (rexel-sidebar-test--make-view
                "work" '(("blk-done" "d") ("blk-err" "e")))
               (rexel-sidebar--server-views data))
      (puthash "blk-done" '(("" . (:state done)))
               (rexel-sidebar--server-statuses data))
      (puthash "blk-err" '(("" . (:state error)))
               (rexel-sidebar--server-statuses data))
      (puthash "blk-done" t hub-seen)
      (setq rexel-sidebar-done-seen-functions
            (list (lambda (_h bid) (gethash bid hub-seen))))
      (setq rexel-sidebar-viewed-functions
            (list (lambda (h bid) (push (cons h bid) viewed))))
      (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                ((symbol-function 'rexel-block-id) (lambda () nil))
                ((symbol-function 'rexel-show-block) #'ignore))
        ;; Hub says blk-done is already seen, so only blk-err needs attention.
        (should (equal (rexel-sidebar--attention-blocks)
                       '((nil "sid-1" "blk-err"))))
        ;; Viewing blk-err fires viewed-functions even though mark-viewed is nil.
        (rexel-sidebar-next-attention)
        (should (equal viewed '((nil . "blk-err"))))
        ;; When Hub marks blk-done unread again, it re-enters attention.
        (remhash "blk-done" hub-seen)
        (should (equal (rexel-sidebar--attention-blocks)
                       '((nil "sid-1" "blk-err") (nil "sid-1" "blk-done"))))))))

(ert-deftest rexel-sidebar-test-unified-attention-tasks-time-and-dedup ()
  "External attention integrates tasks, refines times and respects tracked state."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil))
           (data (rexel-sidebar--server-data nil))
           (task-buf (generate-new-buffer " *test-task*"))
           (origin (generate-new-buffer " *origin*"))
           (visits nil)
           (cur-buf origin))
      (unwind-protect
          (progn
            (with-current-buffer task-buf
              (setq-local rexel-sidebar-attention-id "task-1"))
            (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
            (puthash "sid-1"
                     (rexel-sidebar-test--make-view
                      "work" '(("blk-blocked" "b")
                               ("blk-done-1" "d1")
                               ("blk-done-2" "d2")
                               ("blk-clean" "c")))
                     (rexel-sidebar--server-views data))
            (puthash "blk-blocked" '(("" . (:state blocked)))
                     (rexel-sidebar--server-statuses data))
            (puthash "blk-done-1" '(("" . (:state done)))
                     (rexel-sidebar--server-statuses data))
            (puthash "blk-done-2" '(("" . (:state done)))
                     (rexel-sidebar--server-statuses data))
            ;; Sidebar thinks d1 is older (100 < 200), but Hub knows d2 is older (50).
            (puthash "blk-done-1" '(done . 100.0)
                     (rexel-sidebar--server-status-times data))
            (puthash "blk-done-2" '(done . 200.0)
                     (rexel-sidebar--server-status-times data))
            (setq rexel-sidebar-attention-functions
                  (list
                   (lambda ()
                     (list
                      ;; Tracked block with no local attention: must NOT re-appear.
                      (list :id "blk-clean" :kind 'done :time 10.0
                            :label "ghost" :visit (lambda () (push "ghost" visits)))
                      ;; Tracked block with Hub timestamp: refines ordering.
                      (list :id "blk-done-2" :kind 'done :time 50.0
                            :label "d2" :visit #'ignore)
                      ;; Pending task: ranks between blocked (0) and error/done.
                      (list :id "task-1" :kind 'task :time 80.0
                            :label "Approve PR"
                            :visit (lambda ()
                                     (push "task-1" visits)
                                     (setq cur-buf task-buf)
                                     (set-buffer task-buf)))
                      ;; Remote block on host not connected in rexel.
                      (list :id "blk-remote" :kind 'error :time 70.0
                            :label "remote err"
                            :visit (lambda () (push "blk-remote" visits)))))))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-block-buffer) (lambda (_b) nil))
                      ((symbol-function 'rexel-block-id)
                       (lambda ()
                         (and (eq cur-buf origin) nil)))
                      ((symbol-function 'rexel-show-block)
                       (lambda (_h _s bid &optional _act)
                         (push bid visits)
                         (setq rexel-sidebar--active-block bid))))
              ;; Verify order: blocked -> task-1 -> blk-remote (error) -> blk-done-2 (50) -> blk-done-1 (100).
              (should (equal (mapcar (lambda (it) (plist-get it :id))
                                     (rexel-sidebar--attention-items))
                             '("blk-blocked" "task-1" "blk-remote"
                               "blk-done-2" "blk-done-1")))
              ;; Step 1: blocked.
              (with-current-buffer origin (rexel-sidebar-next-attention))
              (should (equal (car visits) "blk-blocked"))
              ;; Step 2: task-1 (switches to task-buf with attention-id set).
              (rexel-sidebar-next-attention)
              (should (equal (car visits) "task-1"))
              ;; Step 3: from task-buf, attention-id keeps us in the SAME run -> blk-remote!
              (with-current-buffer task-buf (rexel-sidebar-next-attention))
              (should (equal (car visits) "blk-remote"))))
        (kill-buffer task-buf)
        (kill-buffer origin)))))

(ert-deftest rexel-sidebar-test-view-keymap-help-and-item-at-point ()
  "Custom view :keymap overlays local map, populates help and restores on fallback."
  (rexel-sidebar-test--with-clean-state
    (let* ((rexel-sidebar--hosts '(nil))
           (data (rexel-sidebar--server-data nil))
           (vmap (make-sparse-keymap))
           (pmap (make-sparse-keymap)))
      (setf (rexel-sidebar--server-sessions data) '(("sid-1" . "work")))
      (puthash "sid-1"
               (rexel-sidebar-test--make-view "work" '(("blk-1" "shell")))
               (rexel-sidebar--server-views data))
      (fset 'rexel-sidebar-test--bind-cmd
            (lambda () "Bind terminal to a project.\nMore details." (interactive)))
      (fset 'rexel-sidebar-test--del-cmd
            (lambda () "Delete project." (interactive)))
      (unwind-protect
          (progn
            (define-key pmap (kbd "d") #'rexel-sidebar-test--del-cmd)
            (define-key vmap (kbd "b") #'rexel-sidebar-test--bind-cmd)
            (define-key vmap (kbd "P") pmap)
            (setq rexel-sidebar-views
                  `((projects
                     :name "Projects"
                     :keymap ,vmap
                     :groups ,(lambda (blocks)
                                (list (list :id "p1" :label "demo"
                                            :items blocks))))))
            (with-current-buffer (get-buffer-create rexel-sidebar-buffer-name)
              (rexel-sidebar-mode))
            (cl-letf (((symbol-function 'rexel-connected-hosts) (lambda () '(nil)))
                      ((symbol-function 'rexel-attached-p) (lambda (_h _s) t))
                      ((symbol-function 'rexel-block-buffer) (lambda (_b) nil)))
              (with-current-buffer rexel-sidebar-buffer-name
                ;; Hosts view overlays hosts-only keys and omits custom view keys.
                (rexel-sidebar--render)
                (should (eq (key-binding (kbd "b")) 'undefined))
                (should (eq (key-binding (kbd "c")) #'rexel-sidebar-new-tab))
                (should (eq (key-binding (kbd "N")) #'rexel-sidebar-new-session))
                (should (eq (key-binding (kbd "K")) #'rexel-sidebar-destroy-session))
                (rexel-sidebar-help)
                (let ((help (with-current-buffer (help-buffer) (buffer-string))))
                  (should (string-search "Hosts view keys" help))
                  (should (string-search "Create a new terminal tab" help))
                  (should-not (string-search "Projects view keys" help)))
                ;; Switch to custom view overlays :keymap and hides hosts-only keys.
                (rexel-sidebar-switch-view 'projects)
                (should (eq (key-binding (kbd "b")) #'rexel-sidebar-test--bind-cmd))
                (should (eq (key-binding (kbd "P d")) #'rexel-sidebar-test--del-cmd))
                (should (eq (key-binding (kbd "n")) #'rexel-sidebar-next))
                (should (eq (key-binding (kbd "x")) #'rexel-sidebar-close-block))
                (should (eq (key-binding (kbd "c")) 'undefined))
                (should (eq (key-binding (kbd "N")) 'undefined))
                (should (eq (key-binding (kbd "a")) 'undefined))
                (should (eq (key-binding (kbd "K")) 'undefined))
                (should-not (lookup-key rexel-sidebar-mode-map (kbd "b")))
                ;; Public `rexel-sidebar-item-at-point' returns plist or nil.
                (goto-char (point-min))
                (should (eq (plist-get (rexel-sidebar-item-at-point) :type) 'group))
                (forward-line 1)
                (should (equal (plist-get (rexel-sidebar-item-at-point) :bid) "blk-1"))
                (goto-char (point-max))
                (should-not (rexel-sidebar-item-at-point))
                ;; Help includes view-specific keys and omits hosts-only keys.
                (rexel-sidebar-help)
                (let ((help (with-current-buffer (help-buffer) (buffer-string))))
                  (should (string-search "Projects view keys" help))
                  (should-not (string-search "Hosts view keys" help))
                  (should-not (string-search "Create a new terminal tab" help))
                  (should (string-search "Bind terminal to a project." help))
                  (should-not (string-search "More details." help))
                  (should (string-search "P d" help))
                  (should (string-search "Delete project." help)))
                ;; Fallback on error restores hosts map.
                (setq rexel-sidebar-views
                      `((projects :name "Broken" :keymap ,vmap
                                  :groups ,(lambda (_b) (error "boom")))))
                (rexel-sidebar--render)
                (should (eq (key-binding (kbd "b")) 'undefined))
                (should (eq (key-binding (kbd "c")) #'rexel-sidebar-new-tab)))))
        (fmakunbound 'rexel-sidebar-test--bind-cmd)
        (fmakunbound 'rexel-sidebar-test--del-cmd)))))

(provide 'rexel-sidebar-test)

;;; rexel-sidebar-test.el ends here
