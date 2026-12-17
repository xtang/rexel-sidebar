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
         (rexel-sidebar--collapsed (make-hash-table :test #'equal))
         (rexel-sidebar--active-block nil)
         (rexel-sidebar--render-timer nil)
         (rexel-sidebar-icon-function nil)
         (rexel-sidebar-block-label-function nil)
         (rexel-sidebar-show-collapsed-status t)
         (rexel-sidebar-highlight-active-block t)
         (rexel-sidebar-disconnect-on-kill nil)
         (rexel-event-functions nil)
         (rexel-connection-functions nil)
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
      (should-not rexel-sidebar--render-timer))))

(provide 'rexel-sidebar-test)

;;; rexel-sidebar-test.el ends here
