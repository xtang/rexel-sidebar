;;; rexel-sidebar.el --- Sidebar of Rex hosts, sessions and blocks -*- lexical-binding: t; -*-

;; Copyright (c) 2026 xtang

;; Author: xtang
;; URL: https://github.com/xtang/rexel-sidebar
;; Version: 0.2.0
;; Package-Requires: ((emacs "28.1") (ghostel "0.69.0") (rexel "0.8.0"))
;; Keywords: terminals, tools, convenience
;; SPDX-License-Identifier: GPL-3.0-or-later

;; This file is NOT part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A `special-mode' sidebar buffer listing Rex hosts, their sessions
;; (attached and detached) and the terminal blocks in each session,
;; built entirely on `rexel's public API.
;;
;; `rexel-sidebar-toggle' toggles the `*Rex*' side window, and
;; `rexel-sidebar' opens or focuses it.  The window uses
;; `display-buffer-in-side-window' with `no-delete-other-windows' by
;; default, or defers to `display-buffer-alist' when
;; `rexel-sidebar-display-action' is set to `default'.
;;
;; Updates arrive incrementally from `rexel-event-functions' and
;; `rexel-connection-functions' without polling, including live
;; process reports, OSC 7501 program statuses and bell indicators on
;; detached blocks.
;;
;; Quick start:
;;
;;   (use-package rexel-sidebar
;;     :vc (:url "https://github.com/xtang/rexel-sidebar")
;;     :bind ("C-c C-r s" . rexel-sidebar-toggle))

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'ghostel)
(require 'rexel)


;;; Customization

(defgroup rexel-sidebar nil
  "Sidebar listing Rex hosts, sessions and terminal blocks."
  :group 'rexel
  :prefix "rexel-sidebar-")

(defcustom rexel-sidebar-buffer-name "*Rex*"
  "Name of the `rexel-sidebar' buffer."
  :type 'string
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-side 'left
  "Side of the frame where `rexel-sidebar' opens its side window.
Ignored when `rexel-sidebar-display-action' is non-nil."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right)
                 (const :tag "Top" top)
                 (const :tag "Bottom" bottom))
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-width 32
  "Width (or height for top/bottom) of the sidebar window.
Ignored when `rexel-sidebar-display-action' is non-nil."
  :type 'integer
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-display-action nil
  "How `rexel-sidebar' displays its buffer.
When nil, open a dedicated side window on `rexel-sidebar-side' with
`rexel-sidebar-width' and `no-delete-other-windows'.
When `default', call `pop-to-buffer' with no custom action so
`display-buffer-alist' decides placement.
Otherwise, a `display-buffer' action `(FUNCTIONS . ALIST)'."
  :type '(choice (const :tag "Managed side window" nil)
                 (const :tag "Use display-buffer-alist" default)
                 (sexp :tag "Custom display-buffer action"))
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-block-display-action
  '(rexel-sidebar--display-in-main-window)
  "`display-buffer' action used when opening a block from the sidebar.
By default, displays the block in the most recently used non-side window."
  :type 'sexp
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-auto-connect 'local
  "Which known servers to connect to automatically when reverting.
`local' connects only this machine's server when it is running;
`all' connects every known server; nil connects none automatically;
a list of host labels (using nil for this machine's server) connects
only those hosts."
  :type '(choice (const :tag "Local server only" local)
                 (const :tag "All known servers" all)
                 (const :tag "None (connect on demand)" nil)
                 (repeat :tag "Specific hosts"
                         (choice (const :tag "Local" nil) string)))
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-show-collapsed-status t
  "When non-nil, show rolled-up program statuses on collapsed sessions."
  :type 'boolean
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-highlight-active-block t
  "When non-nil, highlight the currently focused Rex block in the sidebar."
  :type 'boolean
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-disconnect-on-kill nil
  "When non-nil, disconnect unattached servers when `*Rex*' is killed.
Servers with at least one attached session are left connected.
Disconnecting stops `event_scope' \"all\" streams from servers Emacs
is not otherwise using."
  :type 'boolean
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-icon-function nil
  "Optional function returning an icon prefix string for a sidebar row.
Called with `(KIND ITEM)', where KIND is `host', `session' or `block',
and ITEM is a plist describing the row (`:host', `:connected', `:state',
`:collapsed', `:sid', `:attached', `:bid', `:live', `:active', `:bell',
`:block', `:process').  Return a string (including any trailing space)
or nil."
  :type '(choice (const :tag "No icons" nil) function)
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-block-label-function nil
  "Optional function returning the display label for a block row.
Called with `(BLOCK PROCESS LIVE-BUFFER)'.  When nil or returning nil,
the default title or foreground process description is used."
  :type '(choice (const :tag "Default" nil) function)
  :group 'rexel-sidebar)

(defcustom rexel-sidebar-view 'hosts
  "Current view displayed in the sidebar buffer.
The built-in host view has ID `hosts'.  Additional view IDs may be
registered in `rexel-sidebar-views'.  If the configured view is not
registered, rendering falls back to `hosts'."
  :type 'symbol
  :group 'rexel-sidebar)

(defvar rexel-sidebar-views nil
  "Alist of `(ID . PLIST)' describing alternative sidebar views.
Each PLIST must contain `:name' (a display string) and `:groups' (a
function called with a list of known block plists and returning a list
of group plists), and may contain `:keymap' (a keymap overlaid on
`rexel-sidebar-mode-map' while the view is rendered).

The `:groups' function is called on every render; it must only read
in-memory state and must not perform I/O or call `rexel-sidebar-refresh'.

Each block plist passed to `:groups' has keys `:host', `:sid',
`:session-label', `:bid', `:block', `:layer', `:process', `:live',
`:statuses', `:bell' and `:active'.

Each returned group plist has keys `:id', `:label', optional
`:annotation' and `:items'.  Each entry of `:items' is either a block
plist from the input (optionally augmented with `:label' or `:suffix'),
or an external block plist with `:host', `:sid', `:bid', `:process',
`:statuses', `:activate' (a function called with a `display-buffer'
action) and optional `:label', `:suffix', `:bell', `:block' and `:layer'.")

(defvar rexel-sidebar-attention-functions nil
  "Hook of zero-argument functions returning external attention items.
Each function returns a list of plists with keys `:id', `:kind' (one of
`blocked', `task', `error', `done' or `bell'), `:time' (numeric epoch
seconds or nil), `:label' (summary string) and `:visit' (a zero-argument
function displaying the item).

For block IDs already tracked by the sidebar, the sidebar decides
whether attention is needed and an external item only supplies `:time'.")

(defvar-local rexel-sidebar-attention-id nil
  "Buffer-local attention item ID for non-Rex buffers.
External attention providers may set this in buffers opened by `:visit'
so repeated invocations of `rexel-sidebar-next-attention' stay in the
same triage run.")

(defvar rexel-sidebar-viewed-functions nil
  "Hook run with `(HOST BID)' when the user views a terminal block.")

(defvar rexel-sidebar-done-seen-functions nil
  "Abnormal hook run with `(HOST BID)' to test whether `done' was seen.
The first function returning non-nil marks the block's `done' status as
already seen.")

(defvar rexel-sidebar-session-filter-functions nil
  "Abnormal hook filtering sessions in the `hosts' view.
Each function is called with a session plist `(:host :sid :label
:attached :collapsed)'.  If any function returns nil, the session is
omitted from the `hosts' view.")


;;; Faces

(defface rexel-sidebar-host-face
  '((t :inherit bold))
  "Face for connected host headings."
  :group 'rexel-sidebar)

(defface rexel-sidebar-host-disconnected-face
  '((t :inherit shadow))
  "Face for disconnected or reconnecting host headings."
  :group 'rexel-sidebar)

(defface rexel-sidebar-session-face
  '((t :inherit font-lock-keyword-face))
  "Face for attached session headings."
  :group 'rexel-sidebar)

(defface rexel-sidebar-session-detached-face
  '((t :inherit shadow))
  "Face for detached session headings."
  :group 'rexel-sidebar)

(defface rexel-sidebar-block-face
  '((t :inherit default))
  "Face for attached terminal block rows."
  :group 'rexel-sidebar)

(defface rexel-sidebar-block-active-face
  '((t :inherit (bold font-lock-function-name-face)))
  "Face for the currently focused terminal block row."
  :group 'rexel-sidebar)

(defface rexel-sidebar-block-detached-face
  '((t :inherit shadow))
  "Face for detached terminal block rows."
  :group 'rexel-sidebar)

(defface rexel-sidebar-muted-face
  '((t :inherit shadow))
  "Face for secondary annotations such as state labels and layer notes."
  :group 'rexel-sidebar)

(defface rexel-sidebar-bell-face
  '((t :inherit warning))
  "Face for unread bell indicators on block rows."
  :group 'rexel-sidebar)

(defface rexel-sidebar-error-face
  '((t :inherit error))
  "Face for inline host connection error indicators."
  :group 'rexel-sidebar)

(defface rexel-sidebar-group-face
  '((t :inherit bold))
  "Face for group headings in custom sidebar views."
  :group 'rexel-sidebar)


;;; State

(cl-defstruct (rexel-sidebar--server
               (:constructor rexel-sidebar--make-server))
  "Cached server state for one host while the sidebar buffer is alive.
SESSIONS is an alist of (SID . LABEL) for all sessions on the server.
VIEWS maps session IDs to their latest `session.view' alists.
PROCESSES maps block IDs to their latest `terminal.process' reports.
STATUSES maps detached block IDs to lists of `(ID . PLIST)' entries.
BELLS maps block IDs with unread bell events to t.
SEEN-DONE maps block IDs whose `done' status has been viewed to t.
STATUS-TIMES maps block IDs to `(STATE . FLOAT-TIME)' of their current
attention state."
  (sessions nil)
  (views (make-hash-table :test #'equal))
  (processes (make-hash-table :test #'equal))
  (statuses (make-hash-table :test #'equal))
  (bells (make-hash-table :test #'equal))
  (seen-done (make-hash-table :test #'equal))
  (status-times (make-hash-table :test #'equal)))

(defconst rexel-sidebar--terminal-creator "com.superlogical.terminal"
  "Creator name of Rex terminal blocks.")

(defconst rexel-sidebar--attention-urgency '(blocked error done)
  "Program status states considered needing attention, most urgent first.")

(defconst rexel-sidebar--attention-kind-order '(blocked task error done bell)
  "Unified attention kinds ordered from most urgent to least urgent.")

(defvar rexel-sidebar--hosts nil
  "Known host labels, each a string or nil for this machine's server.")

(defvar rexel-sidebar--data (make-hash-table :test #'equal)
  "Map from host label to its `rexel-sidebar--server' snapshot.")

(defvar rexel-sidebar--conn-state (make-hash-table :test #'equal)
  "Map from host label to transient state (`connecting' or `lost').")

(defvar rexel-sidebar--conn-errors (make-hash-table :test #'equal)
  "Map from host label to its most recent connection error message.")

(defvar rexel-sidebar--collapsed (make-hash-table :test #'equal)
  "Set of collapsed host and session keys.")

(defvar rexel-sidebar--active-block nil
  "Block ID of the most recently focused Rex block buffer, or nil.")

(defvar rexel-sidebar--attention-run nil
  "Active attention triage run plist, or nil.
Keys are `:windows', `:buffer', `:visited' and `:offered'.")

(defvar rexel-sidebar--render-timer nil
  "Debounced timer for re-rendering the sidebar buffer.")

(defvar rexel-sidebar-mode-map)
(defvar rexel-sidebar-hosts-map)

(defvar-local rexel-sidebar--rendered-view nil
  "The `(ID . PLIST)' custom view last rendered in this buffer, or nil.")


;;; Helpers

(defun rexel-sidebar--error-string (err)
  "Return a readable string for an error alist ERR from `rexel-request'."
  (or (alist-get 'message err)
      (alist-get 'code err)
      "unknown error"))

(defconst rexel-sidebar--server-length
  (length (cl-struct-slot-info 'rexel-sidebar--server))
  "Expected record length of `rexel-sidebar--server' instances.")

(defun rexel-sidebar--upgrade-server (entry)
  "Return ENTRY upgraded to the current `rexel-sidebar--server' layout."
  (if (and (rexel-sidebar--server-p entry)
           (= (length entry) rexel-sidebar--server-length))
      entry
    (let ((fresh (rexel-sidebar--make-server)))
      (when (rexel-sidebar--server-p entry)
        (let ((copy-len (min (length entry) rexel-sidebar--server-length)))
          (dotimes (i (1- copy-len))
            (aset fresh (1+ i) (aref entry (1+ i))))))
      fresh)))

(defun rexel-sidebar--migrate-data ()
  "Upgrade any cached `rexel-sidebar--server' records after a hot reload."
  (when (hash-table-p rexel-sidebar--data)
    (let (stale)
      (maphash (lambda (host entry)
                 (unless (and (rexel-sidebar--server-p entry)
                              (= (length entry) rexel-sidebar--server-length))
                   (push (cons host entry) stale)))
               rexel-sidebar--data)
      (pcase-dolist (`(,host . ,entry) stale)
        (puthash host (rexel-sidebar--upgrade-server entry)
                 rexel-sidebar--data)))))

(defun rexel-sidebar--server-data (host)
  "Return the `rexel-sidebar--server' for HOST, creating or upgrading it."
  (let ((entry (gethash host rexel-sidebar--data)))
    (if (and (rexel-sidebar--server-p entry)
             (= (length entry) rexel-sidebar--server-length))
        entry
      (puthash host (rexel-sidebar--upgrade-server entry)
               rexel-sidebar--data))))

(defun rexel-sidebar--connected-p (host)
  "Return non-nil if Emacs has an open connection to HOST."
  (and (member host (rexel-connected-hosts)) t))

(defun rexel-sidebar--block-buffer (host bid)
  "Return the live buffer showing block BID on HOST, or nil."
  (when-let* ((buf (rexel-block-buffer bid))
              ((equal (rexel-host buf) host)))
    buf))

(defun rexel-sidebar--tab-terminal-blocks (tab)
  "Return TAB's terminal blocks as `(BLOCK . LAYER)', tiled layer first."
  (let (blocks)
    (seq-doseq (layer (alist-get 'layers tab))
      (seq-doseq (block (alist-get 'blocks layer))
        (when (equal (alist-get 'creator_name block)
                     rexel-sidebar--terminal-creator)
          (push (cons block layer) blocks))))
    (nreverse blocks)))

(defun rexel-sidebar--view-terminal-block-ids (view)
  "Return the block IDs of all terminal blocks in VIEW."
  (let (bids)
    (seq-doseq (tab (alist-get 'windows view))
      (pcase-dolist (`(,block . ,_) (rexel-sidebar--tab-terminal-blocks tab))
        (push (alist-get 'block_id block) bids)))
    (nreverse bids)))

(defun rexel-sidebar--block-window-id (view bid)
  "Return the `window_id' of the tab in VIEW containing block BID, or nil."
  (catch 'found
    (seq-doseq (tab (alist-get 'windows view))
      (pcase-dolist (`(,block . ,_) (rexel-sidebar--tab-terminal-blocks tab))
        (when (equal (alist-get 'block_id block) bid)
          (throw 'found (alist-get 'window_id tab)))))
    nil))

(defun rexel-sidebar--layer-note (layer)
  "Return \" (floating)\" or \" (minimized)\" for LAYER above tiled, else \"\"."
  (cond ((null layer) "")
        ((equal (alist-get 'state layer) "minimized") " (minimized)")
        ((equal (alist-get 'kind layer) "tiled") "")
        (t " (floating)")))

(defun rexel-sidebar--home-relative (dir home)
  "Return DIR with a leading HOME directory written as ~."
  (let ((home (and home (file-name-as-directory home))))
    (cond ((null home) dir)
          ((equal (file-name-as-directory dir) home) "~")
          ((string-prefix-p home dir)
           (concat "~/" (substring dir (length home))))
          (t dir))))

(defun rexel-sidebar--block-description (block process)
  "Describe BLOCK from its `terminal.process' report PROCESS, or its label."
  (let* ((fg (alist-get 'foreground process))
         (program (seq-some (lambda (key) (alist-get key fg))
                            '(script argv0 name)))
         (cwd (alist-get 'cwd fg)))
    (if (or (null program) (member (alist-get 'name fg) '(nil "login" "rex")))
        (let ((label (alist-get 'label block)))
          (if (member label '(nil "")) "block" label))
      (concat (string-remove-prefix "-" (file-name-nondirectory program))
              (when cwd
                (concat " in " (rexel-sidebar--home-relative
                                cwd (alist-get 'home process))))))))

(defun rexel-sidebar--block-statuses (host bid)
  "Return program status records for block BID on HOST."
  (if-let* ((live (rexel-sidebar--block-buffer host bid)))
      (buffer-local-value 'ghostel-program-status live)
    (when-let* ((data (gethash host rexel-sidebar--data)))
      (gethash bid (rexel-sidebar--server-statuses data)))))

(defun rexel-sidebar--session-statuses (host sid)
  "Return combined program status records across all blocks of SID on HOST."
  (when-let* ((data (gethash host rexel-sidebar--data))
              (view (gethash sid (rexel-sidebar--server-views data))))
    (mapcan (lambda (bid)
              (copy-sequence (rexel-sidebar--block-statuses host bid)))
            (rexel-sidebar--view-terminal-block-ids view))))

(defun rexel-sidebar--auto-connect-p (host)
  "Return non-nil if HOST should connect automatically on revert."
  (pcase rexel-sidebar-auto-connect
    ('local (null host))
    ('all t)
    ((pred listp) (member host rexel-sidebar-auto-connect))
    (_ nil)))

(defun rexel-sidebar--clear-bell (host bid)
  "Clear any unread bell flag for block BID on HOST.
Return non-nil if a bell flag was cleared."
  (when-let* ((data (gethash host rexel-sidebar--data))
              (bells (rexel-sidebar--server-bells data))
              ((gethash bid bells)))
    (remhash bid bells)
    t))

(defun rexel-sidebar--block-has-state-p (host bid state)
  "Return non-nil if block BID on HOST has a program status in STATE."
  (seq-some (lambda (entry) (eq (plist-get (cdr entry) :state) state))
            (rexel-sidebar--block-statuses host bid)))

(defun rexel-sidebar--block-done-seen-p (host bid)
  "Return non-nil if block BID on HOST has had its `done' status viewed."
  (or (when-let* ((data (gethash host rexel-sidebar--data)))
        (gethash bid (rexel-sidebar--server-seen-done data)))
      (and (run-hook-with-args-until-success
            'rexel-sidebar-done-seen-functions host bid)
           t)))

(defun rexel-sidebar--block-focused-p (host bid)
  "Return non-nil if block BID on HOST is currently focused by the user."
  (and (equal bid rexel-sidebar--active-block)
       (if-let* ((buf (rexel-sidebar--block-buffer host bid)))
           (and (eq (window-buffer (selected-window)) buf)
                (not (null (frame-focus-state))))
         t)))

(defun rexel-sidebar--attention-state (host bid)
  "Return the highest-urgency attention symbol for block BID on HOST, or nil.
Returns one of `blocked', `error', `done' (only while unread), or `bell'."
  (let* ((recs (rexel-sidebar--block-statuses host bid))
         (states (mapcar (lambda (entry) (plist-get (cdr entry) :state)) recs))
         (done-seen (rexel-sidebar--block-done-seen-p host bid))
         (data (gethash host rexel-sidebar--data))
         (bell (and data (gethash bid (rexel-sidebar--server-bells data)))))
    (or (cl-loop for state in rexel-sidebar--attention-urgency
                 when (and (memq state states)
                           (not (and (eq state 'done) done-seen)))
                 return state)
        (and bell 'bell))))

(defun rexel-sidebar--sync-status-time (host bid)
  "Keep the waiting timestamp for block BID on HOST in sync with its state."
  (when-let* ((data (gethash host rexel-sidebar--data)))
    (let* ((times (rexel-sidebar--server-status-times data))
           (state (rexel-sidebar--attention-state host bid))
           (cur (gethash bid times)))
      (cond
       ((null state)
        (remhash bid times))
       ((not (eq (car cur) state))
        (puthash bid (cons state (float-time)) times))))))

(defun rexel-sidebar--note-status-change (host bid &optional new-state)
  "Update unread `done' and timestamp tracking for block BID on HOST.
Optional NEW-STATE is the state of a newly updated status record."
  (when-let* ((data (gethash host rexel-sidebar--data)))
    (let ((seen-done (rexel-sidebar--server-seen-done data)))
      (cond
       ((not (rexel-sidebar--block-has-state-p host bid 'done))
        (remhash bid seen-done))
       ((eq new-state 'done)
        (if (rexel-sidebar--block-focused-p host bid)
            (puthash bid t seen-done)
          (remhash bid seen-done)))))
    (rexel-sidebar--sync-status-time host bid)))

(defun rexel-sidebar--mark-viewed (host bid)
  "Mark block BID on HOST as viewed, clearing unread bell and `done' state.
Return non-nil if any unread indicator was cleared."
  (let ((changed (rexel-sidebar--clear-bell host bid)))
    (when-let* ((data (gethash host rexel-sidebar--data)))
      (when (and (rexel-sidebar--block-has-state-p host bid 'done)
                 (not (gethash bid (rexel-sidebar--server-seen-done data))))
        (puthash bid t (rexel-sidebar--server-seen-done data))
        (setq changed t))
      (rexel-sidebar--sync-status-time host bid))
    changed))

(defun rexel-sidebar--notify-viewed (host bid)
  "Run `rexel-sidebar-viewed-functions' for block BID on HOST."
  (run-hook-with-args 'rexel-sidebar-viewed-functions host bid))

(defun rexel-sidebar--one-line (text)
  "Return the first non-empty line of TEXT, trimmed."
  (or (seq-find (lambda (line) (not (string-empty-p line)))
                (mapcar #'string-trim (split-string (or text "") "\n")))
      ""))

(defun rexel-sidebar--main-window ()
  "Return the most recently used non-side window outside the sidebar."
  (let* ((sidebar-buf (get-buffer rexel-sidebar-buffer-name))
         (usable (lambda (win)
                   (and (not (window-parameter win 'window-side))
                        (not (eq (window-buffer win) sidebar-buf)))))
         (candidates (seq-filter usable (window-list nil 'nomini))))
    (or (car (sort candidates
                   (lambda (a b) (> (window-use-time a) (window-use-time b)))))
        (window-main-window))))

(defun rexel-sidebar--display-in-main-window (buffer alist)
  "Display BUFFER in the most recently used non-side window with ALIST.
Intended as a `display-buffer' action function."
  (when-let* ((win (rexel-sidebar--main-window))
              ((window-live-p win)))
    (window--display-buffer buffer win 'reuse alist)))

(defun rexel-sidebar--display-in-split (buffer alist)
  "Display BUFFER in a new split beside the main window with ALIST.
Intended as a `display-buffer' action function."
  (when-let* ((main (rexel-sidebar--main-window))
              ((window-live-p main)))
    (let ((win (or (ignore-errors (split-window main nil 'right))
                   (ignore-errors (split-window-sensibly main))
                   main)))
      (window--display-buffer buffer win (if (eq win main) 'reuse 'window)
                              alist))))

(defun rexel-sidebar--peek-display-action (sidebar-win)
  "Return a `display-buffer' action that keeps focus on SIDEBAR-WIN."
  (cons (lambda (buffer alist)
          (let ((win (or (rexel-sidebar--display-in-main-window buffer alist)
                         (display-buffer-use-some-window
                          buffer (cons '(inhibit-same-window . t) alist)))))
            (when (window-live-p sidebar-win)
              (run-at-time 0 nil
                           (lambda ()
                             (when (window-live-p sidebar-win)
                               (select-window sidebar-win)))))
            win))
        nil))

(defun rexel-sidebar--find-block-record (host sid bid)
  "Return `(BLOCK . LAYER)' for BID in session SID on HOST, or nil."
  (when-let* ((data (gethash host rexel-sidebar--data))
              (view (gethash sid (rexel-sidebar--server-views data))))
    (catch 'found
      (seq-doseq (tab (alist-get 'windows view))
        (dolist (entry (rexel-sidebar--tab-terminal-blocks tab))
          (when (equal (alist-get 'block_id (car entry)) bid)
            (throw 'found entry))))
      nil)))

(defun rexel-sidebar--block-summary (host sid bid)
  "Return a concise display label for block BID in session SID on HOST."
  (let* ((live (rexel-sidebar--block-buffer host bid))
         (data (gethash host rexel-sidebar--data))
         (proc (and data (gethash bid (rexel-sidebar--server-processes data))))
         (block (car (rexel-sidebar--find-block-record host sid bid))))
    (substring-no-properties
     (if block
         (rexel-sidebar--block-label block proc live)
       (or (and live (buffer-name live)) bid)))))

(defun rexel-sidebar--status-detail (recs)
  "Return a human-readable summary of program status records RECS, or nil."
  (when recs
    (mapconcat
     (lambda (entry)
       (let* ((plist (cdr entry))
              (state (plist-get plist :state))
              (app (plist-get plist :app))
              (kind (plist-get plist :kind))
              (msg (or (plist-get plist :msg)
                       (plist-get plist :message))))
         (string-join
          (delq nil
                (list (and app (not (string-empty-p app)) app)
                      (and state (symbol-name state))
                      (and kind (format "(%s)" kind))
                      (and msg (not (string-empty-p msg))
                           (concat "— " msg))))
          " ")))
     recs
     "; ")))

(defun rexel-sidebar--host-tooltip (host ready conn-state err)
  "Return `help-echo' tooltip string for HOST.
READY indicates an open connection, CONN-STATE any transient state,
and ERR the last connection error string."
  (string-join
   (delq nil
         (list (format "Host: %s (%s)"
                       (or host "local")
                       (cond (ready "connected")
                             ((eq conn-state 'lost) "reconnecting")
                             ((eq conn-state 'connecting) "connecting")
                             (t "disconnected")))
               (when err (format "Error: %s" err))
               (if ready
                   "RET/TAB: fold · N: new session · D: disconnect"
                 "RET: connect · N: new session")))
   "\n"))

(defun rexel-sidebar--session-tooltip (host sid label attached recs)
  "Return `help-echo' tooltip string for session SID (LABEL) on HOST.
ATTACHED indicates whether Emacs is attached, and RECS holds rolled-up
program status records."
  (let* ((data (gethash host rexel-sidebar--data))
         (view (and data (gethash sid (rexel-sidebar--server-views data))))
         (count (and view (length (rexel-sidebar--view-terminal-block-ids view))))
         (detail (rexel-sidebar--status-detail recs)))
    (string-join
     (delq nil
           (list (format "Session: %s on %s (%s%s)"
                         label (or host "local")
                         (if attached "attached" "detached")
                         (if count (format ", %d block%s" count
                                           (if (= count 1) "" "s"))
                           ""))
                 (when detail (format "Status: %s" detail))
                 "RET/TAB: fold · a: attach · =: sync layout · c: new tab"))
     "\n")))

(defun rexel-sidebar--block-tooltip (host block proc live recs bell note
                                          &optional custom-label)
  "Return `help-echo' tooltip string for BLOCK on HOST.
PROC is its process report, LIVE its buffer if attached, RECS its
program status records, BELL its unread bell flag, and NOTE its layer
annotation.  When CUSTOM-LABEL is non-nil, use it instead of computing
the default block label."
  (let* ((label (substring-no-properties
                 (or custom-label
                     (rexel-sidebar--block-label block proc live))))
         (fg (alist-get 'foreground proc))
         (cwd (alist-get 'cwd fg))
         (detail (rexel-sidebar--status-detail recs)))
    (string-join
     (delq nil
           (list (concat label note)
                 (format "Host: %s (%s)" (or host "local")
                         (if live "attached" "detached"))
                 (when cwd
                   (format "Directory: %s"
                           (rexel-sidebar--home-relative
                            cwd (alist-get 'home proc))))
                 (when detail (format "Status: %s" detail))
                 (when bell "Unread bell")
                 "RET: open · SPC: peek · s: split · m: move tab · x: close"))
     "\n")))


;;; Server queries

(defun rexel-sidebar--discover-hosts ()
  "Populate `rexel-sidebar--hosts' from known and connected Rex servers."
  (let ((hosts (copy-sequence (rexel-known-hosts))))
    (dolist (host (rexel-connected-hosts))
      (unless (member host hosts)
        (setq hosts (append hosts (list host)))))
    (setq rexel-sidebar--hosts hosts)))

(defun rexel-sidebar--fetch-session (host sid)
  "Fetch view, process reports and detached statuses for SID on HOST."
  (when (rexel-sidebar--connected-p host)
    (rexel-request
     host "session.view" `((session_id . ,sid))
     (lambda (view err)
       (when (and (null err) (get-buffer rexel-sidebar-buffer-name))
         (let ((data (rexel-sidebar--server-data host)))
           (puthash sid view (rexel-sidebar--server-views data))
           (when-let* ((label (alist-get 'label view)))
             (setf (alist-get sid (rexel-sidebar--server-sessions data)
                              nil nil #'equal)
                   label))
           (rexel-sidebar--schedule-render)
           (dolist (bid (rexel-sidebar--view-terminal-block-ids view))
             (rexel-request
              host "com.superlogical.terminal.process"
              `((session_id . ,sid) (block_id . ,bid))
              (lambda (res proc-err)
                (when (and (null proc-err)
                           (get-buffer rexel-sidebar-buffer-name))
                  (puthash bid res (rexel-sidebar--server-processes data))
                  (rexel-sidebar--schedule-render))))
             (unless (rexel-sidebar--block-buffer host bid)
               (rexel-request
                host "com.superlogical.terminal.program_status"
                `((session_id . ,sid) (block_id . ,bid))
                (lambda (res status-err)
                  (when (and (null status-err)
                             (get-buffer rexel-sidebar-buffer-name))
                    (puthash bid
                             (mapcar #'rexel-status-entry
                                     (alist-get 'records res))
                             (rexel-sidebar--server-statuses data))
                    (rexel-sidebar--note-status-change host bid)
                    (rexel-sidebar--schedule-render))))))))))))

(defun rexel-sidebar--fetch-host (host)
  "Subscribe to all events on HOST, list its sessions and fetch their views."
  (when (rexel-sidebar--connected-p host)
    (rexel-request
     host "session.attach_all" '((event_scope . "all"))
     (lambda (result err)
       (cond
        (err
         (message "rexel-sidebar: session.attach_all: %s"
                  (rexel-sidebar--error-string err)))
        ((get-buffer rexel-sidebar-buffer-name)
         (let ((data (rexel-sidebar--server-data host))
               (sessions nil))
           (seq-doseq (s (alist-get 'sessions result))
             (let* ((sid (alist-get 'session_id s))
                    (label (or (alist-get 'label s)
                               (substring sid (max 0 (- (length sid) 6))))))
               (push (cons sid label) sessions)))
           (setf (rexel-sidebar--server-sessions data) (nreverse sessions))
           (rexel-sidebar--schedule-render)
           (pcase-dolist (`(,sid . ,_) (rexel-sidebar--server-sessions data))
             (rexel-sidebar--fetch-session host sid)))))))))

(defun rexel-sidebar--connect-host (host &optional callback)
  "Connect to HOST and fetch its sessions.
Call optional CALLBACK without arguments once the connection is open."
  (if (rexel-sidebar--connected-p host)
      (progn
        (remhash host rexel-sidebar--conn-errors)
        (rexel-sidebar--fetch-host host)
        (when callback (funcall callback)))
    (remhash host rexel-sidebar--conn-errors)
    (puthash host 'connecting rexel-sidebar--conn-state)
    (rexel-sidebar--schedule-render)
    (condition-case err
        (rexel-connect host callback)
      (error
       (let ((msg (error-message-string err)))
         (remhash host rexel-sidebar--conn-state)
         (puthash host msg rexel-sidebar--conn-errors)
         (message "rexel-sidebar: %s" msg)
         (rexel-sidebar--schedule-render))))))

(defun rexel-sidebar--revert (&optional _ignore-auto _noconfirm)
  "Refresh known hosts and sessions in the sidebar buffer."
  (rexel-sidebar--discover-hosts)
  (dolist (host rexel-sidebar--hosts)
    (cond
     ((rexel-sidebar--connected-p host)
      (rexel-sidebar--fetch-host host))
     ((rexel-sidebar--auto-connect-p host)
      (rexel-sidebar--connect-host host))))
  (rexel-sidebar--schedule-render))


;;; Events and active-block tracking

(defun rexel-sidebar--drop-session (host sid)
  "Drop session SID from HOST's cached snapshot."
  (when-let* ((data (gethash host rexel-sidebar--data)))
    (setf (rexel-sidebar--server-sessions data)
          (assoc-delete-all sid (rexel-sidebar--server-sessions data)))
    (remhash sid (rexel-sidebar--server-views data))))

(defun rexel-sidebar--on-connection (host state)
  "Update the sidebar when HOST's connection enters STATE.
Installed on `rexel-connection-functions'."
  (when (get-buffer rexel-sidebar-buffer-name)
    (pcase state
      ('connected
       (remhash host rexel-sidebar--conn-state)
       (remhash host rexel-sidebar--conn-errors)
       (unless (member host rexel-sidebar--hosts)
         (setq rexel-sidebar--hosts (append rexel-sidebar--hosts (list host))))
       (rexel-sidebar--fetch-host host)
       (rexel-sidebar--schedule-render))
      ('lost
       (puthash host 'lost rexel-sidebar--conn-state)
       (rexel-sidebar--schedule-render))
      ('closed
       (remhash host rexel-sidebar--conn-state)
       (remhash host rexel-sidebar--conn-errors)
       (remhash host rexel-sidebar--data)
       (rexel-sidebar--schedule-render)))))

(defun rexel-sidebar--on-server-event (type payload sid host)
  "Update the sidebar incrementally for server event TYPE with PAYLOAD.
SID is the session ID (nil for server-level events) and HOST the server
label, as passed to `rexel-event-functions'."
  (when (get-buffer rexel-sidebar-buffer-name)
    (pcase type
      ("session_created"
       (rexel-sidebar--fetch-host host))
      ("session_destroyed"
       (rexel-sidebar--drop-session host
                                    (or sid (alist-get 'session_id payload)))
       (rexel-sidebar--schedule-render))
      ("session_view_changed"
       (if (when-let* ((data (gethash host rexel-sidebar--data)))
             (assoc sid (rexel-sidebar--server-sessions data)))
           (rexel-sidebar--fetch-session host sid)
         (rexel-sidebar--fetch-host host)))
      ("block_closed"
       (when-let* ((data (gethash host rexel-sidebar--data))
                   (bid (alist-get 'block_id payload)))
         (remhash bid (rexel-sidebar--server-processes data))
         (remhash bid (rexel-sidebar--server-statuses data))
         (remhash bid (rexel-sidebar--server-bells data))
         (remhash bid (rexel-sidebar--server-seen-done data))
         (remhash bid (rexel-sidebar--server-status-times data)))
       (rexel-sidebar--fetch-session host sid))
      ((or "client_connected" "client_disconnected")
       (rexel-sidebar--schedule-render))
      ("block_event"
       (when (equal (alist-get 'creator_name payload)
                    rexel-sidebar--terminal-creator)
         (when-let* ((data (gethash host rexel-sidebar--data))
                     (bid (alist-get 'block_id payload)))
           (let ((event (alist-get 'payload payload)))
             (pcase (alist-get 'name payload)
               ("process_changed"
                (puthash bid event (rexel-sidebar--server-processes data))
                (rexel-sidebar--schedule-render))
               ("program_status_changed"
                (when-let* ((record (alist-get 'record event)))
                  (let ((entry (rexel-status-entry record))
                        (statuses (rexel-sidebar--server-statuses data)))
                    (setf (alist-get (car entry) (gethash bid statuses)
                                     nil nil #'equal)
                          (cdr entry))
                    (rexel-sidebar--note-status-change
                     host bid (plist-get (cdr entry) :state))
                    (rexel-sidebar--schedule-render))))
               ("program_status_removed"
                (when-let* ((ids (alist-get 'ids event))
                            (statuses (rexel-sidebar--server-statuses data))
                            (cur (gethash bid statuses)))
                  (puthash bid
                           (seq-remove (lambda (e)
                                         (seq-contains-p ids (car e)))
                                       cur)
                           statuses)
                  (rexel-sidebar--note-status-change host bid)
                  (rexel-sidebar--schedule-render)))
               ("bell"
                (unless (equal bid rexel-sidebar--active-block)
                  (puthash bid t (rexel-sidebar--server-bells data))
                  (rexel-sidebar--sync-status-time host bid)
                  (rexel-sidebar--schedule-render)))))))))))

(defun rexel-sidebar--on-program-status (_id _old new)
  "Handle live `ghostel-program-status-functions' updates with NEW record."
  (when (get-buffer rexel-sidebar-buffer-name)
    (when (rexel-block-p)
      (rexel-sidebar--note-status-change
       (rexel-host) (rexel-block-id) (plist-get new :state)))
    (rexel-sidebar--schedule-render)))

(defun rexel-sidebar--on-window-change (_frame)
  "Update the tracked active Rex block when window selection changes."
  (when (get-buffer rexel-sidebar-buffer-name)
    (let ((buf (window-buffer (selected-window))))
      (unless (equal (buffer-name buf) rexel-sidebar-buffer-name)
        (let ((bid (and (rexel-block-p buf) (rexel-block-id buf)))
              (host (and (rexel-block-p buf) (rexel-host buf)))
              (changed nil))
          (when bid
            (let ((was-attending (rexel-sidebar--attention-state host bid))
                  (switched (not (equal bid rexel-sidebar--active-block))))
              (setq changed (rexel-sidebar--mark-viewed host bid))
              (when (or changed was-attending switched)
                (rexel-sidebar--notify-viewed host bid))))
          (unless (equal bid rexel-sidebar--active-block)
            (setq rexel-sidebar--active-block bid)
            (when rexel-sidebar-highlight-active-block
              (setq changed t)))
          (when changed
            (rexel-sidebar--schedule-render)))))))


;;; Rendering

(defun rexel-sidebar--toggle-collapsed (key)
  "Toggle collapsed state for node KEY."
  (if (gethash key rexel-sidebar--collapsed)
      (remhash key rexel-sidebar--collapsed)
    (puthash key t rexel-sidebar--collapsed)))

(defun rexel-sidebar--item-key (item)
  "Return a stable identity key for line property ITEM."
  (pcase (plist-get item :type)
    ('host    (list 'host (plist-get item :host)))
    ('session (list 'session (plist-get item :host)
                    (plist-get item :sid)))
    ('group   (list 'group (plist-get item :view)
                    (plist-get item :id)))
    ('block   (list 'block (plist-get item :bid)))))

(defun rexel-sidebar--block-label (block proc live)
  "Return the display text for BLOCK, using PROC and its LIVE buffer."
  (or (and rexel-sidebar-block-label-function
           (funcall rexel-sidebar-block-label-function block proc live))
      (and live
           (let ((title (buffer-local-value 'ghostel-title live)))
             (and (stringp title) (not (string-empty-p title)) title)))
      (rexel-sidebar--block-description block proc)))

(defun rexel-sidebar--icon (kind props)
  "Return optional icon string for KIND and PROPS, or \"\"."
  (or (and rexel-sidebar-icon-function
           (funcall rexel-sidebar-icon-function kind props))
      ""))

(defun rexel-sidebar--apply-default-face (text face)
  "Return a copy of TEXT with FACE applied to spans that have no `face'."
  (let ((copy (copy-sequence text))
        (pos 0)
        (len (length text)))
    (while (< pos len)
      (let ((next (next-single-property-change pos 'face copy len)))
        (unless (get-text-property pos 'face copy)
          (put-text-property pos next 'face face copy))
        (setq pos next)))
    copy))

(define-button-type 'rexel-sidebar-button
  'face nil
  'follow-link t)

(defun rexel-sidebar--insert-block (host sid block layer)
  "Insert a row for BLOCK of session SID on HOST.
LAYER is the block's layer alist."
  (let* ((bid (alist-get 'block_id block))
         (live (rexel-sidebar--block-buffer host bid))
         (active (and rexel-sidebar-highlight-active-block
                      (equal bid rexel-sidebar--active-block)))
         (data (gethash host rexel-sidebar--data))
         (proc (and data (gethash bid (rexel-sidebar--server-processes data))))
         (recs (rexel-sidebar--block-statuses host bid))
         (status (and recs (ghostel-status-label recs)))
         (bell (and data (gethash bid (rexel-sidebar--server-bells data))))
         (note (rexel-sidebar--layer-note layer))
         (face (cond (active 'rexel-sidebar-block-active-face)
                     (live 'rexel-sidebar-block-face)
                     (t 'rexel-sidebar-block-detached-face)))
         (item (list :type 'block :host host :sid sid :bid bid))
         (icon-props (list :host host :sid sid :bid bid :live (and live t)
                           :active active :bell bell
                           :block block :process proc))
         (echo (rexel-sidebar--block-tooltip
                host block proc live recs bell note))
         (start (point)))
    (insert "    ")
    (let ((beg (point)))
      (insert (rexel-sidebar--icon 'block icon-props))
      (when (and status (not (string-empty-p status)))
        (insert (string-trim-left status) " "))
      (when bell
        (insert (propertize "!" 'face 'rexel-sidebar-bell-face) " "))
      (insert (rexel-sidebar--apply-default-face
               (rexel-sidebar--block-label block proc live)
               face))
      (unless (string-empty-p note)
        (insert (propertize note 'face 'rexel-sidebar-muted-face)))
      (make-text-button beg (point)
                        :type 'rexel-sidebar-button
                        'help-echo echo
                        'action (lambda (_btn) (rexel-sidebar--activate item))))
    (put-text-property start (point) 'help-echo echo)
    (insert "\n")
    (put-text-property start (point) 'rexel-sidebar-item item)))

(defun rexel-sidebar--insert-session (host sid label)
  "Insert the header and blocks for session SID (LABEL) on HOST."
  (let* ((attached (rexel-attached-p host sid))
         (collapsed (gethash (list 'session host sid) rexel-sidebar--collapsed))
         (recs (rexel-sidebar--session-statuses host sid))
         (status (when (and collapsed rexel-sidebar-show-collapsed-status recs)
                   (ghostel-status-label recs)))
         (item (list :type 'session :host host :sid sid))
         (icon-props (list :host host :sid sid :label label
                           :attached attached :collapsed collapsed))
         (echo (rexel-sidebar--session-tooltip host sid label attached recs))
         (start (point)))
    (insert "  ")
    (let ((beg (point)))
      (insert (rexel-sidebar--icon 'session icon-props))
      (insert (propertize label
                          'face (if attached
                                    'rexel-sidebar-session-face
                                  'rexel-sidebar-session-detached-face)))
      (when (and status (not (string-empty-p status)))
        (insert status))
      (when collapsed
        (insert (propertize " ..." 'face 'rexel-sidebar-muted-face)))
      (unless attached
        (insert (propertize "  detached" 'face 'rexel-sidebar-muted-face)))
      (make-text-button beg (point)
                        :type 'rexel-sidebar-button
                        'help-echo echo
                        'action (lambda (_btn) (rexel-sidebar--activate item))))
    (put-text-property start (point) 'help-echo echo)
    (insert "\n")
    (put-text-property start (point) 'rexel-sidebar-item item)
    (unless collapsed
      (when-let* ((data (gethash host rexel-sidebar--data))
                  (view (gethash sid (rexel-sidebar--server-views data))))
        (seq-doseq (tab (alist-get 'windows view))
          (pcase-dolist (`(,block . ,layer)
                         (rexel-sidebar--tab-terminal-blocks tab))
            (rexel-sidebar--insert-block host sid block layer)))))))

(defun rexel-sidebar--session-visible-p (host sid label)
  "Return non-nil if session SID (LABEL) on HOST passes session filters."
  (or (null rexel-sidebar-session-filter-functions)
      (let ((props (list :host host :sid sid :label label
                         :attached (rexel-attached-p host sid)
                         :collapsed (gethash (list 'session host sid)
                                             rexel-sidebar--collapsed))))
        (run-hook-with-args-until-failure
         'rexel-sidebar-session-filter-functions props))))

(defun rexel-sidebar--active-view ()
  "Return `(ID . PLIST)' for the active custom view, or nil for `hosts'."
  (unless (eq rexel-sidebar-view 'hosts)
    (assoc rexel-sidebar-view rexel-sidebar-views)))

(defun rexel-sidebar--collect-blocks ()
  "Return plists for all terminal blocks on currently connected hosts."
  (let (blocks)
    (dolist (host rexel-sidebar--hosts)
      (when (rexel-sidebar--connected-p host)
        (when-let* ((data (gethash host rexel-sidebar--data)))
          (pcase-dolist (`(,sid . ,slabel) (rexel-sidebar--server-sessions data))
            (when-let* ((view (gethash sid (rexel-sidebar--server-views data))))
              (seq-doseq (tab (alist-get 'windows view))
                (pcase-dolist (`(,block . ,layer)
                               (rexel-sidebar--tab-terminal-blocks tab))
                  (let* ((bid (alist-get 'block_id block))
                         (live (rexel-sidebar--block-buffer host bid))
                         (proc (gethash bid (rexel-sidebar--server-processes data)))
                         (recs (rexel-sidebar--block-statuses host bid))
                         (bell (and (gethash bid (rexel-sidebar--server-bells data)) t))
                         (active (and rexel-sidebar-highlight-active-block
                                      (equal bid rexel-sidebar--active-block))))
                    (push (list :host host
                                :sid sid
                                :session-label slabel
                                :bid bid
                                :block block
                                :layer layer
                                :process proc
                                :live live
                                :statuses recs
                                :bell bell
                                :active active)
                          blocks)))))))))
    (nreverse blocks)))

(defun rexel-sidebar--host-match-p (a b)
  "Return non-nil if host labels A and B name the same host."
  (or (equal a b)
      (and (stringp a) (stringp b)
           (string-equal-ignore-case a b))))

(defun rexel-sidebar--truncate-for-suffix (label prefix-width tail-width)
  "Truncate LABEL so PREFIX-WIDTH + LABEL + TAIL-WIDTH fits the sidebar.
Preserves at least 6 columns for LABEL so narrow windows stay readable."
  (let* ((win (get-buffer-window (current-buffer)))
         (avail (if (window-live-p win)
                    (window-body-width win)
                  rexel-sidebar-width))
         (max-w (max 6 (- avail prefix-width tail-width))))
    (if (> (string-width label) max-w)
        (truncate-string-to-width label max-w nil nil "…")
      label)))

(defun rexel-sidebar--insert-view-block (view-id gid entry)
  "Insert a block row for ENTRY inside group GID of custom view VIEW-ID."
  (let* ((host (plist-get entry :host))
         (sid (plist-get entry :sid))
         (bid (plist-get entry :bid))
         (activate (plist-get entry :activate))
         (live (or (rexel-sidebar--block-buffer host bid)
                   (plist-get entry :live)))
         (active (and rexel-sidebar-highlight-active-block
                      (equal bid rexel-sidebar--active-block)))
         (data (gethash host rexel-sidebar--data))
         (block (or (plist-get entry :block) `((block_id . ,bid))))
         (layer (plist-get entry :layer))
         (proc (or (and data (gethash bid (rexel-sidebar--server-processes data)))
                   (plist-get entry :process)))
         (recs (if (and (null activate) (rexel-sidebar--connected-p host))
                   (rexel-sidebar--block-statuses host bid)
                 (or (rexel-sidebar--block-statuses host bid)
                     (plist-get entry :statuses))))
         (status (and recs (ghostel-status-label recs)))
         (bell (if (and (null activate) (rexel-sidebar--connected-p host))
                   (and data (gethash bid (rexel-sidebar--server-bells data)))
                 (or (and data (gethash bid (rexel-sidebar--server-bells data)))
                     (plist-get entry :bell))))
         (note (rexel-sidebar--layer-note layer))
         (suffix (plist-get entry :suffix))
         (has-suffix (and (stringp suffix) (not (string-empty-p suffix))))
         (suffix-sep (if (and has-suffix (string-prefix-p " " suffix)) "" "  "))
         (raw-label (or (plist-get entry :label)
                        (rexel-sidebar--block-label block proc live)))
         (face (cond (active 'rexel-sidebar-block-active-face)
                     (live 'rexel-sidebar-block-face)
                     (t 'rexel-sidebar-block-detached-face)))
         (item (list :type 'block :host host :sid sid :bid bid
                     :view view-id :group gid :activate activate))
         (icon-props (list :host host :sid sid :bid bid :live (and live t)
                           :active active :bell bell
                           :block block :process proc))
         (icon-str (rexel-sidebar--icon 'block icon-props))
         (status-str (if (and status (not (string-empty-p status)))
                         (concat (string-trim-left status) " ")
                       ""))
         (bell-str (if bell
                       (concat (propertize "!" 'face 'rexel-sidebar-bell-face) " ")
                     ""))
         (label (if has-suffix
                    (rexel-sidebar--truncate-for-suffix
                     raw-label
                     (+ 2 (string-width icon-str)
                        (string-width status-str)
                        (string-width bell-str))
                     (+ (string-width note)
                        (string-width suffix-sep)
                        (string-width suffix)))
                  raw-label))
         (echo (rexel-sidebar--block-tooltip
                host block proc live recs bell note raw-label))
         (start (point)))
    (insert "  ")
    (let ((beg (point)))
      (insert icon-str status-str bell-str)
      (insert (rexel-sidebar--apply-default-face label face))
      (unless (string-empty-p note)
        (insert (propertize note 'face 'rexel-sidebar-muted-face)))
      (when has-suffix
        (insert suffix-sep
                (rexel-sidebar--apply-default-face
                 suffix 'rexel-sidebar-muted-face)))
      (make-text-button beg (point)
                        :type 'rexel-sidebar-button
                        'help-echo echo
                        'action (lambda (_btn) (rexel-sidebar--activate item))))
    (put-text-property start (point) 'help-echo echo)
    (insert "\n")
    (put-text-property start (point) 'rexel-sidebar-item item)))

(defun rexel-sidebar--insert-group (view-id group)
  "Insert heading and block rows for GROUP in custom view VIEW-ID."
  (let* ((gid (plist-get group :id))
         (label (or (plist-get group :label) (format "%s" gid)))
         (annotation (plist-get group :annotation))
         (has-ann (and (stringp annotation) (not (string-empty-p annotation))))
         (ann-sep (if (and has-ann (string-prefix-p " " annotation)) "" "  "))
         (items (plist-get group :items))
         (collapsed (and items
                         (gethash (list 'group view-id gid)
                                  rexel-sidebar--collapsed)))
         (item (list :type 'group :view view-id :id gid
                     :foldable (and items t)))
         (icon-props (list :view view-id :id gid :label label
                           :collapsed collapsed :count (length items)))
         (custom-icon (rexel-sidebar--icon 'group icon-props))
         (prefix (cond ((not (string-empty-p custom-icon)) custom-icon)
                       ((null items) "")
                       (collapsed "▸ ")
                       (t "▾ ")))
         (echo (format "%s (%d item%s)\nRET/TAB: fold"
                       label (length items)
                       (if (= (length items) 1) "" "s")))
         (start (point)))
    (let ((beg (point)))
      (insert prefix)
      (insert (rexel-sidebar--apply-default-face
               label 'rexel-sidebar-group-face))
      (when has-ann
        (insert ann-sep
                (rexel-sidebar--apply-default-face
                 annotation 'rexel-sidebar-muted-face)))
      (when collapsed
        (insert (propertize " ..." 'face 'rexel-sidebar-muted-face)))
      (make-text-button beg (point)
                        :type 'rexel-sidebar-button
                        'help-echo echo
                        'action (lambda (_btn) (rexel-sidebar--activate item))))
    (put-text-property start (point) 'help-echo echo)
    (insert "\n")
    (put-text-property start (point) 'rexel-sidebar-item item)
    (unless collapsed
      (dolist (entry items)
        (rexel-sidebar--insert-view-block view-id gid entry)))))

(defun rexel-sidebar--insert-host (host)
  "Insert the heading and sessions for HOST."
  (let* ((ready (rexel-sidebar--connected-p host))
         (collapsed (gethash (list 'host host) rexel-sidebar--collapsed))
         (conn-state (gethash host rexel-sidebar--conn-state))
         (conn-err (and (not ready) (gethash host rexel-sidebar--conn-errors)))
         (state (cond (ready "")
                      ((eq conn-state 'lost) "  reconnecting...")
                      ((eq conn-state 'connecting) "  connecting...")
                      (conn-err
                       (concat "  error: " (rexel-sidebar--one-line conn-err)))
                      (t "  disconnected")))
         (state-face (if conn-err
                         'rexel-sidebar-error-face
                       'rexel-sidebar-muted-face))
         (item (list :type 'host :host host))
         (icon-props (list :host host :connected ready
                           :state (or conn-state (if ready 'connected 'closed))
                           :collapsed collapsed))
         (echo (rexel-sidebar--host-tooltip host ready conn-state conn-err))
         (start (point)))
    (let ((beg (point)))
      (insert (rexel-sidebar--icon 'host icon-props))
      (insert (propertize (or host "local")
                          'face (if ready
                                    'rexel-sidebar-host-face
                                  'rexel-sidebar-host-disconnected-face)))
      (when (and ready collapsed)
        (insert (propertize " ..." 'face 'rexel-sidebar-muted-face)))
      (unless (string-empty-p state)
        (insert (propertize state 'face state-face)))
      (make-text-button beg (point)
                        :type 'rexel-sidebar-button
                        'help-echo echo
                        'action (lambda (_btn) (rexel-sidebar--activate item))))
    (put-text-property start (point) 'help-echo echo)
    (insert "\n")
    (put-text-property start (point) 'rexel-sidebar-item item)
    (when (and ready (not collapsed))
      (when-let* ((data (gethash host rexel-sidebar--data)))
        (let ((sessions (rexel-sidebar--server-sessions data)))
          (if (null sessions)
              (insert (propertize "  (no sessions)\n"
                                  'face 'rexel-sidebar-muted-face))
            (pcase-dolist (`(,sid . ,slabel) sessions)
              (when (rexel-sidebar--session-visible-p host sid slabel)
                (rexel-sidebar--insert-session host sid slabel)))))))))

(defun rexel-sidebar--item-key-at (pos)
  "Return the identity key of the sidebar item on the line of POS, or nil."
  (save-excursion
    (goto-char (min pos (point-max)))
    (when-let* ((it (or (get-text-property (point) 'rexel-sidebar-item)
                        (get-text-property (line-beginning-position)
                                           'rexel-sidebar-item))))
      (rexel-sidebar--item-key it))))

(defun rexel-sidebar--find-item-pos (key)
  "Return the position of the row with identity KEY in current buffer, or nil."
  (when key
    (save-excursion
      (goto-char (point-min))
      (let ((found nil))
        (while (and (not found) (not (eobp)))
          (let ((it (get-text-property (point) 'rexel-sidebar-item)))
            (if (and it (equal (rexel-sidebar--item-key it) key))
                (setq found (point))
              (forward-line 1))))
        found))))

(defun rexel-sidebar--find-block-pos (bid)
  "Return the position of the row for block ID BID in current buffer, or nil."
  (when bid
    (save-excursion
      (goto-char (point-min))
      (let ((found nil))
        (while (and (not found) (not (eobp)))
          (let ((it (get-text-property (point) 'rexel-sidebar-item)))
            (if (and it (eq (plist-get it :type) 'block)
                     (equal (plist-get it :bid) bid))
                (setq found (point))
              (forward-line 1))))
        found))))

(defun rexel-sidebar--bring-row-into-view (win pos)
  "Put WIN's point at POS and scroll WIN minimally if POS is off-screen."
  (set-window-point win pos)
  (let ((height (window-body-height win))
        (top (line-number-at-pos (window-start win)))
        (at (line-number-at-pos pos)))
    (unless (and (>= at top) (< at (+ top height)))
      (set-window-start
       win
       (save-excursion
         (goto-char pos)
         (forward-line (- 1 (max 1 height)))
         (point))
       t))))

(defun rexel-sidebar--render-hosts ()
  "Insert the built-in hosts view into the current sidebar buffer."
  (setq mode-name "Rex"
        rexel-sidebar--rendered-view nil)
  (use-local-map (make-composed-keymap rexel-sidebar-hosts-map
                                       rexel-sidebar-mode-map))
  (if (null rexel-sidebar--hosts)
      (insert (propertize "No Rex servers found.  Press g to refresh.\n"
                          'face 'rexel-sidebar-muted-face))
    (let ((first t))
      (dolist (host rexel-sidebar--hosts)
        (unless first (insert "\n"))
        (setq first nil)
        (rexel-sidebar--insert-host host)))))

(defun rexel-sidebar--render-custom-view (view-id spec groups)
  "Insert GROUPS for custom view VIEW-ID described by SPEC."
  (setq mode-name (format "Rex[%s]" (or (plist-get spec :name) view-id))
        rexel-sidebar--rendered-view (cons view-id spec))
  (let ((vmap (plist-get spec :keymap)))
    (use-local-map (if (keymapp vmap)
                       (make-composed-keymap vmap rexel-sidebar-mode-map)
                     rexel-sidebar-mode-map)))
  (let ((covered nil)
        (first t))
    (dolist (group groups)
      (dolist (entry (plist-get group :items))
        (push (plist-get entry :host) covered)))
    (let ((footer (seq-remove
                   (lambda (host)
                     (or (rexel-sidebar--connected-p host)
                         (seq-some (lambda (h)
                                     (rexel-sidebar--host-match-p h host))
                                   covered)))
                   rexel-sidebar--hosts)))
      (if (and (null groups) (null footer))
          (insert (propertize "No items.  Press g to refresh.\n"
                              'face 'rexel-sidebar-muted-face))
        (dolist (group groups)
          (unless first (insert "\n"))
          (setq first nil)
          (rexel-sidebar--insert-group view-id group))
        (dolist (host footer)
          (unless first (insert "\n"))
          (setq first nil)
          (rexel-sidebar--insert-host host))))))

(defun rexel-sidebar--render ()
  "Re-render the sidebar buffer from connected hosts and cached snapshots."
  (when-let* ((buf (get-buffer rexel-sidebar-buffer-name)))
    (with-current-buffer buf
      (let* ((wins (get-buffer-window-list buf nil t))
             (saved (mapcar (lambda (win)
                              (list win
                                    (rexel-sidebar--item-key-at
                                     (window-point win))
                                    (line-number-at-pos (window-start win))))
                            wins))
             (old-key (rexel-sidebar--item-key-at (point)))
             (view (rexel-sidebar--active-view))
             (groups nil)
             (use-custom nil)
             (inhibit-read-only t))
        ;; Compute groups before erasing so provider errors never blank the buffer.
        (when view
          (condition-case err
              (let ((fn (plist-get (cdr view) :groups)))
                (unless (functionp fn)
                  (error "Missing :groups function"))
                (setq groups (funcall fn (rexel-sidebar--collect-blocks))
                      use-custom t))
            (error
             (message "rexel-sidebar: view %s failed: %s"
                      (car view) (error-message-string err)))))
        (erase-buffer)
        (if use-custom
            (rexel-sidebar--render-custom-view (car view) (cdr view) groups)
          (rexel-sidebar--render-hosts))
        (goto-char (or (rexel-sidebar--find-item-pos old-key) (point-min)))
        (pcase-dolist (`(,win ,key ,start-line) saved)
          (when (window-live-p win)
            (set-window-start
             win
             (save-excursion
               (goto-char (point-min))
               (forward-line (max 0 (1- start-line)))
               (point))
             t)
            (set-window-point
             win (or (rexel-sidebar--find-item-pos key) (point-min)))
            (when (and rexel-sidebar-highlight-active-block
                       (not (eq win (selected-window)))
                       (not (equal (window-parameter win 'rexel-sidebar-followed)
                                   rexel-sidebar--active-block)))
              (unless rexel-sidebar--active-block
                (set-window-parameter win 'rexel-sidebar-followed nil))
              (when-let* ((row (rexel-sidebar--find-block-pos
                                rexel-sidebar--active-block)))
                (set-window-parameter win 'rexel-sidebar-followed
                                      rexel-sidebar--active-block)
                (rexel-sidebar--bring-row-into-view win row)))))))))

(defun rexel-sidebar--schedule-render (&rest _)
  "Schedule a debounced re-render of the sidebar buffer."
  (when (get-buffer rexel-sidebar-buffer-name)
    (unless rexel-sidebar--render-timer
      (setq rexel-sidebar--render-timer
            (run-with-timer
             0.05 nil
             (lambda ()
               (setq rexel-sidebar--render-timer nil)
               (rexel-sidebar--render)))))))

(defun rexel-sidebar-refresh ()
  "Schedule a re-render of the sidebar buffer if it exists."
  (rexel-sidebar--schedule-render))


;;; Commands

(defun rexel-sidebar-item-at-point ()
  "Return the sidebar item plist at point, or nil if none."
  (or (get-text-property (point) 'rexel-sidebar-item)
      (get-text-property (line-beginning-position) 'rexel-sidebar-item)))

(defun rexel-sidebar--item-at-point ()
  "Return the `rexel-sidebar-item' plist at point, or signal a user error."
  (or (rexel-sidebar-item-at-point)
      (user-error "No Rex item at point")))

(defun rexel-sidebar--require-connected (host)
  "Ensure HOST has an open connection, or signal a user error."
  (unless (rexel-sidebar--connected-p host)
    (user-error "Rex server is not connected"))
  host)

(defun rexel-sidebar--session-at-point ()
  "Return `(HOST SID LABEL)' for the session or block at point."
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (memq (plist-get item :type) '(session block))
      (user-error "Point is not on a session or block"))
    (let* ((host (rexel-sidebar--require-connected (plist-get item :host)))
           (sid (plist-get item :sid))
           (data (gethash host rexel-sidebar--data))
           (label (and data
                       (alist-get sid (rexel-sidebar--server-sessions data)
                                  nil nil #'equal))))
      (list host sid label))))

(defun rexel-sidebar--activate (item)
  "Activate host, session, group or block ITEM."
  (pcase (plist-get item :type)
    ('host
     (let ((host (plist-get item :host)))
       (if (rexel-sidebar--connected-p host)
           (progn
             (rexel-sidebar--toggle-collapsed (list 'host host))
             (rexel-sidebar--render))
         (rexel-sidebar--connect-host host))))
    ('session
     (rexel-sidebar--toggle-collapsed
      (list 'session (plist-get item :host) (plist-get item :sid)))
     (rexel-sidebar--render))
    ('group
     (when (plist-get item :foldable)
       (rexel-sidebar--toggle-collapsed
        (list 'group (plist-get item :view) (plist-get item :id)))
       (rexel-sidebar--render)))
    ('block
     (let ((host (plist-get item :host))
           (sid (plist-get item :sid))
           (bid (plist-get item :bid))
           (activate (plist-get item :activate)))
       (if activate
           (progn
             (when (rexel-sidebar--mark-viewed host bid)
               (rexel-sidebar--schedule-render))
             (rexel-sidebar--notify-viewed host bid)
             (funcall activate rexel-sidebar-block-display-action))
         (rexel-sidebar--require-connected host)
         (when (rexel-sidebar--mark-viewed host bid)
           (rexel-sidebar--schedule-render))
         (rexel-sidebar--notify-viewed host bid)
         (rexel-show-block host sid bid rexel-sidebar-block-display-action))))))

(defun rexel-sidebar--block-at-point ()
  "Return `(HOST SID BID)' for the terminal block at point, or signal error."
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (eq (plist-get item :type) 'block)
      (user-error "Point is not on a block"))
    (list (rexel-sidebar--require-connected (plist-get item :host))
          (plist-get item :sid)
          (plist-get item :bid))))

(defun rexel-sidebar-peek ()
  "Display the terminal block at point in the main window without leaving."
  (interactive)
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (eq (plist-get item :type) 'block)
      (user-error "Point is not on a block"))
    (let* ((host (plist-get item :host))
           (sid (plist-get item :sid))
           (bid (plist-get item :bid))
           (activate (plist-get item :activate))
           (peek-action (rexel-sidebar--peek-display-action (selected-window))))
      (if activate
          (progn
            (when (rexel-sidebar--mark-viewed host bid)
              (rexel-sidebar--schedule-render))
            (rexel-sidebar--notify-viewed host bid)
            (funcall activate peek-action))
        (rexel-sidebar--require-connected host)
        (let ((live (rexel-sidebar--block-buffer host bid)))
          (when (rexel-sidebar--mark-viewed host bid)
            (rexel-sidebar--schedule-render))
          (rexel-sidebar--notify-viewed host bid)
          (if live
              (display-buffer live rexel-sidebar-block-display-action)
            (rexel-show-block host sid bid peek-action)))))))

(defun rexel-sidebar-split ()
  "Open the terminal block at point in a new split beside the main window."
  (interactive)
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (eq (plist-get item :type) 'block)
      (user-error "Point is not on a block"))
    (let ((host (plist-get item :host))
          (sid (plist-get item :sid))
          (bid (plist-get item :bid))
          (activate (plist-get item :activate))
          (split-action (cons #'rexel-sidebar--display-in-split nil)))
      (if activate
          (progn
            (when (rexel-sidebar--mark-viewed host bid)
              (rexel-sidebar--schedule-render))
            (rexel-sidebar--notify-viewed host bid)
            (funcall activate split-action))
        (rexel-sidebar--require-connected host)
        (when (rexel-sidebar--mark-viewed host bid)
          (rexel-sidebar--schedule-render))
        (rexel-sidebar--notify-viewed host bid)
        (rexel-show-block host sid bid split-action)))))

(defun rexel-sidebar--move (step)
  "Move point by STEP lines to the next Rex item, staying put if none."
  (let ((pos (point)))
    (forward-line step)
    (while (and (not (if (> step 0) (eobp) (bobp)))
                (not (get-text-property (point) 'rexel-sidebar-item)))
      (forward-line step))
    (unless (get-text-property (point) 'rexel-sidebar-item)
      (goto-char pos))))

(defun rexel-sidebar-next ()
  "Move point to the next Rex item."
  (interactive)
  (rexel-sidebar--move 1))

(defun rexel-sidebar-previous ()
  "Move point to the previous Rex item."
  (interactive)
  (rexel-sidebar--move -1))

(defun rexel-sidebar-activate ()
  "Activate the Rex item at point."
  (interactive)
  (rexel-sidebar--activate (rexel-sidebar--item-at-point)))

(defun rexel-sidebar-switch-view (&optional view)
  "Switch the sidebar to VIEW, or cycle through registered views.
With a prefix argument interactively, prompt for a view."
  (interactive
   (let ((choices (cons (cons "Hosts" 'hosts)
                        (mapcar (lambda (entry)
                                  (cons (or (plist-get (cdr entry) :name)
                                            (symbol-name (car entry)))
                                        (car entry)))
                                rexel-sidebar-views))))
     (unless rexel-sidebar-views
       (user-error "No alternative sidebar views registered"))
     (list (if current-prefix-arg
               (cdr (assoc (completing-read "Sidebar view: " choices nil t)
                           choices))
             (let* ((ids (mapcar #'cdr choices))
                    (cur (or (car (rexel-sidebar--active-view)) 'hosts))
                    (idx (or (cl-position cur ids) 0)))
               (nth (mod (1+ idx) (length ids)) ids))))))
  (unless (or (eq view 'hosts) (assq view rexel-sidebar-views))
    (user-error "Unknown sidebar view: %s" view))
  (setq rexel-sidebar-view view)
  (rexel-sidebar--render)
  (let ((name (if (eq view 'hosts)
                  "Hosts"
                (or (plist-get (alist-get view rexel-sidebar-views) :name)
                    (symbol-name view)))))
    (message "Rex sidebar view: %s" name)))

(defun rexel-sidebar-toggle-collapse ()
  "Toggle collapsed state of the host, session or group at point."
  (interactive)
  (let* ((item (rexel-sidebar--item-at-point))
         (key (pcase (plist-get item :type)
                ('host (list 'host (plist-get item :host)))
                ('group (list 'group (plist-get item :view)
                              (plist-get item :id)))
                ('session (list 'session (plist-get item :host)
                                (plist-get item :sid)))
                ('block
                 (if (plist-get item :view)
                     (list 'group (plist-get item :view)
                           (plist-get item :group))
                   (list 'session (plist-get item :host)
                         (plist-get item :sid)))))))
    (rexel-sidebar--toggle-collapsed key)
    (rexel-sidebar--render)))

(defun rexel-sidebar-toggle-collapse-all ()
  "Collapse all sessions or groups if any is expanded, otherwise expand all."
  (interactive)
  (let ((keys nil)
        (any-open nil))
    (if (rexel-sidebar--active-view)
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (let ((it (get-text-property (point) 'rexel-sidebar-item)))
              (when (and (eq (plist-get it :type) 'group)
                         (plist-get it :foldable))
                (let ((key (list 'group (plist-get it :view)
                                 (plist-get it :id))))
                  (push key keys)
                  (unless (gethash key rexel-sidebar--collapsed)
                    (setq any-open t)))))
            (forward-line 1)))
      (dolist (host rexel-sidebar--hosts)
        (when-let* ((data (gethash host rexel-sidebar--data)))
          (pcase-dolist (`(,sid . ,_) (rexel-sidebar--server-sessions data))
            (let ((key (list 'session host sid)))
              (push key keys)
              (unless (gethash key rexel-sidebar--collapsed)
                (setq any-open t)))))))
    (dolist (key keys)
      (if any-open
          (puthash key t rexel-sidebar--collapsed)
        (remhash key rexel-sidebar--collapsed)))
    (rexel-sidebar--render)))

(defun rexel-sidebar-attach ()
  "Attach to the session at point."
  (interactive)
  (pcase-let ((`(,host ,sid ,_) (rexel-sidebar--session-at-point)))
    (rexel-attach-session host sid)))

(defun rexel-sidebar-sync-layout ()
  "Attach to the session at point and rebuild windows from its layout."
  (interactive)
  (pcase-let ((`(,host ,sid ,_) (rexel-sidebar--session-at-point)))
    (rexel-attach-session host sid 'layout)))

(defun rexel-sidebar-detach ()
  "Detach from the attached session at point."
  (interactive)
  (pcase-let ((`(,host ,sid ,_) (rexel-sidebar--session-at-point)))
    (unless (rexel-attached-p host sid)
      (user-error "Session is not attached"))
    (rexel-detach-session host sid)))

(defun rexel-sidebar-new-tab ()
  "Open a new terminal tab in the session at point."
  (interactive)
  (pcase-let ((`(,host ,sid ,_) (rexel-sidebar--session-at-point)))
    (rexel-create-tab
     host sid nil
     (lambda (new-sid new-bid)
       (rexel-show-block host new-sid new-bid
                         rexel-sidebar-block-display-action)))))

(defun rexel-sidebar-new-session (&optional label)
  "Create a Rex session labelled LABEL on the host at point.
Interactively, ask for LABEL only with a prefix argument, as
`rexel-new-session' does."
  (interactive
   (list (and current-prefix-arg (read-string "Session label: "))))
  (let* ((item (rexel-sidebar--item-at-point))
         (host (if (eq (plist-get item :type) 'group)
                   (user-error "Point is not on a host, session or block")
                 (plist-get item :host)))
         (dir default-directory)
         (create
          (lambda ()
            (let ((default-directory dir))
              (rexel-create-session
               host label
               (lambda (sid bid)
                 (rexel-show-block host sid bid
                                   rexel-sidebar-block-display-action)))))))
    (if (rexel-sidebar--connected-p host)
        (funcall create)
      (rexel-sidebar--connect-host host create))))

(defun rexel-sidebar-rename-session ()
  "Rename the session at point."
  (interactive)
  (pcase-let* ((`(,host ,sid ,current) (rexel-sidebar--session-at-point))
               (label (read-string "Session label: " (or current ""))))
    (rexel-request
     host "session.set_label"
     `((session_id . ,sid) (label . ,label))
     (lambda (_result err)
       (if err
           (message "rexel-sidebar: session.set_label: %s"
                    (rexel-sidebar--error-string err))
         (rexel-sidebar--fetch-session host sid))))))

(defun rexel-sidebar-move-tab ()
  "Move the tab of the block at point to another session on the same host."
  (interactive)
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (eq (plist-get item :type) 'block)
      (user-error "Point is not on a block"))
    (let* ((host (rexel-sidebar--require-connected (plist-get item :host)))
           (sid (plist-get item :sid))
           (bid (plist-get item :bid))
           (data (gethash host rexel-sidebar--data))
           (others (and data
                        (seq-remove (lambda (s) (equal (car s) sid))
                                    (rexel-sidebar--server-sessions data)))))
      (unless others
        (user-error "No other session on %s" (or host "local")))
      (let* ((choices (mapcar (lambda (s) (cons (cdr s) (car s))) others))
             (choice (completing-read "Move tab to session: " choices nil t))
             (target (cdr (assoc choice choices))))
        (if-let* ((buf (rexel-sidebar--block-buffer host bid)))
            (with-current-buffer buf
              (rexel-move-tab target))
          (let* ((view (and data (gethash sid (rexel-sidebar--server-views data))))
                 (wid (and view (rexel-sidebar--block-window-id view bid))))
            (unless wid
              (user-error "Cannot determine tab for block %s" bid))
            (rexel-request
             host "session.transfer_window"
             `((session_id . ,sid)
               (window_id . ,wid)
               (target_session_id . ,target)))))))))

(defun rexel-sidebar-close-block ()
  "Close the terminal block at point."
  (interactive)
  (let ((item (rexel-sidebar--item-at-point)))
    (unless (eq (plist-get item :type) 'block)
      (user-error "Point is not on a block"))
    (let* ((host (rexel-sidebar--require-connected (plist-get item :host)))
           (sid (plist-get item :sid))
           (bid (plist-get item :bid))
           (buf (rexel-sidebar--block-buffer host bid)))
      (if buf
          (with-current-buffer buf
            (rexel-close-block))
        (when (yes-or-no-p "Close this Rex block? ")
          (rexel-request host "block.close"
                         `((session_id . ,sid) (block_id . ,bid))))))))

(defun rexel-sidebar-destroy-session ()
  "Destroy the session at point after confirmation."
  (interactive)
  (when (rexel-sidebar--active-view)
    (user-error "Destroy session is only available in the hosts view"))
  (pcase-let ((`(,host ,sid ,label) (rexel-sidebar--session-at-point)))
    (when (yes-or-no-p
           (format "Destroy Rex session %s and its programs? " (or label sid)))
      (rexel-request host "session.destroy" `((session_id . ,sid))))))

(defun rexel-sidebar-disconnect ()
  "Disconnect from the Rex server at point."
  (interactive)
  (let* ((item (rexel-sidebar--item-at-point))
         (host (if (eq (plist-get item :type) 'group)
                   (user-error "Point is not on a host, session or block")
                 (rexel-sidebar--require-connected (plist-get item :host)))))
    (when (or (not (rexel-sidebar--host-attached-p host))
              (yes-or-no-p
               (format "Detach all sessions and disconnect from %s? "
                       (or host "local"))))
      (rexel-disconnect host))))

(defun rexel-sidebar--attention-kind-rank (kind)
  "Return numeric urgency rank for attention KIND (lower is more urgent)."
  (or (cl-position kind rexel-sidebar--attention-kind-order)
      (length rexel-sidebar--attention-kind-order)))

(defun rexel-sidebar--attention-rank (host bid)
  "Return urgency rank for block BID on HOST, or nil if no attention needed."
  (when-let* ((state (rexel-sidebar--attention-state host bid)))
    (rexel-sidebar--attention-kind-rank state)))

(defun rexel-sidebar--attention-time (host bid)
  "Return waiting start timestamp for block BID on HOST, or 0 if unknown."
  (or (when-let* ((data (gethash host rexel-sidebar--data))
                  (entry (gethash bid (rexel-sidebar--server-status-times data))))
        (cdr entry))
      0))

(defun rexel-sidebar--attention-items ()
  "Return merged attention item plists, most urgent and oldest first.
Combines blocks tracked by the sidebar with items returned by
`rexel-sidebar-attention-functions'.  For tracked block IDs, the sidebar
decides whether attention is needed and external entries only refine
`:time'."
  (let ((tracked (make-hash-table :test #'equal))
        (local-by-id (make-hash-table :test #'equal))
        (external-by-id (make-hash-table :test #'equal))
        (merged nil))
    (dolist (host rexel-sidebar--hosts)
      (when (rexel-sidebar--connected-p host)
        (when-let* ((data (gethash host rexel-sidebar--data)))
          (pcase-dolist (`(,sid . ,_) (rexel-sidebar--server-sessions data))
            (when-let* ((view (gethash sid (rexel-sidebar--server-views data))))
              (dolist (bid (rexel-sidebar--view-terminal-block-ids view))
                (puthash bid t tracked)
                (when-let* ((state (rexel-sidebar--attention-state host bid)))
                  (let ((item (list :id bid
                                    :kind state
                                    :rank (rexel-sidebar--attention-kind-rank state)
                                    :time (rexel-sidebar--attention-time host bid)
                                    :label (rexel-sidebar--block-summary host sid bid)
                                    :host host
                                    :sid sid
                                    :bid bid
                                    :builtin t)))
                    (puthash bid item local-by-id)
                    (push item merged)))))))))
    (dolist (fn rexel-sidebar-attention-functions)
      (dolist (ext (funcall fn))
        (let* ((id (plist-get ext :id))
               (kind (plist-get ext :kind))
               (rank (rexel-sidebar--attention-kind-rank kind))
               (etime (plist-get ext :time))
               (time (if (numberp etime) etime 0)))
          (when id
            (if (gethash id tracked)
                (when-let* ((local (gethash id local-by-id))
                            ((and (numberp etime) (> etime 0))))
                  (plist-put local :time etime))
              (let ((prev (gethash id external-by-id))
                    (cand (list :id id
                                :kind kind
                                :rank rank
                                :time time
                                :label (or (plist-get ext :label)
                                           (format "%s" id))
                                :visit (plist-get ext :visit))))
                (when (or (null prev)
                          (< rank (plist-get prev :rank))
                          (and (= rank (plist-get prev :rank))
                               (< time (plist-get prev :time))))
                  (puthash id cand external-by-id))))))))
    (maphash (lambda (_id item) (push item merged)) external-by-id)
    (sort (nreverse merged)
          (lambda (a b)
            (let ((ra (plist-get a :rank))
                  (rb (plist-get b :rank)))
              (if (= ra rb)
                  (< (plist-get a :time) (plist-get b :time))
                (< ra rb)))))))

(defun rexel-sidebar--attention-blocks ()
  "Return `(HOST SID BID)' triples for built-in blocks needing attention."
  (let (out)
    (dolist (item (rexel-sidebar--attention-items))
      (when (plist-get item :builtin)
        (push (list (plist-get item :host)
                    (plist-get item :sid)
                    (plist-get item :bid))
              out)))
    (nreverse out)))

(defun rexel-sidebar--origin-buffer-name ()
  "Return the name of the main buffer the user was working in."
  (let ((win (if (equal (buffer-name) rexel-sidebar-buffer-name)
                 (rexel-sidebar--main-window)
               (selected-window))))
    (if (window-live-p win)
        (buffer-name (window-buffer win))
      (buffer-name))))

;;;###autoload
(defun rexel-sidebar-next-attention ()
  "Show the most urgent item needing attention across Rex and extensions.
Considers `blocked', `task', `error', unread `done' and unread `bell'
items across connected servers tracked by the sidebar as well as any
items returned by `rexel-sidebar-attention-functions'.  Within the same
urgency level, items waiting longest come first.

Once all items in a triage run have been handled, invoking this command
offers to return to the window layout where the run began; pressing it
once more restores that layout."
  (interactive)
  (let* ((items (rexel-sidebar--attention-items))
         (cur (or rexel-sidebar-attention-id
                  (rexel-block-id)
                  rexel-sidebar--active-block))
         (run (and rexel-sidebar--attention-run
                   (member cur (plist-get rexel-sidebar--attention-run :visited))
                   rexel-sidebar--attention-run)))
    (cond
     (items
      (let* ((visited (plist-get run :visited))
             (unvisited (seq-remove (lambda (it)
                                      (member (plist-get it :id) visited))
                                    items))
             (next (or (car unvisited)
                       (let ((idx (cl-position cur items
                                               :key (lambda (it) (plist-get it :id))
                                               :test #'equal)))
                         (nth (if idx (mod (1+ idx) (length items)) 0) items))))
             (id (plist-get next :id))
             (reason (plist-get next :kind))
             (label (plist-get next :label))
             (base (or run
                       (list :windows (current-window-configuration)
                             :buffer (rexel-sidebar--origin-buffer-name))))
             (new-visited (if unvisited (cons id visited) (list id))))
        (setq rexel-sidebar--attention-run
              (list :windows (plist-get base :windows)
                    :buffer (plist-get base :buffer)
                    :visited new-visited
                    :offered nil))
        (if (plist-get next :builtin)
            (let ((host (plist-get next :host))
                  (sid (plist-get next :sid))
                  (bid (plist-get next :bid)))
              (when (rexel-sidebar--mark-viewed host bid)
                (rexel-sidebar--schedule-render))
              (rexel-sidebar--notify-viewed host bid)
              (rexel-show-block host sid bid rexel-sidebar-block-display-action))
          (when-let* ((visit (plist-get next :visit)))
            (funcall visit)))
        (let ((more (length (seq-remove
                             (lambda (it) (equal (plist-get it :id) id))
                             (rexel-sidebar--attention-items)))))
          (if (> more 0)
              (message "%s: %s (%d more waiting)" label reason more)
            (message "%s: %s" label reason)))))
     ((not run)
      (setq rexel-sidebar--attention-run nil)
      (user-error "No Rex block needs attention"))
     ((plist-get run :offered)
      (let ((origin (plist-get run :buffer))
            (cfg (plist-get run :windows)))
        (setq rexel-sidebar--attention-run nil)
        (when (window-configuration-p cfg)
          (set-window-configuration cfg))
        (message "Returned to %s" (or origin "previous layout"))))
     (t
      (setq rexel-sidebar--attention-run
            (plist-put (copy-sequence run) :offered t))
      (message
       "No Rex block needs attention; %s again returns to %s"
       (substitute-command-keys "\\[rexel-sidebar-next-attention]")
       (or (plist-get run :buffer) "previous layout"))))))

(defconst rexel-sidebar--help-commands
  '((rexel-sidebar-activate "Connect host, fold/unfold, or open block")
    (rexel-sidebar-peek "Show block in main window without leaving")
    (rexel-sidebar-split "Open block in a split beside the main window")
    (rexel-sidebar-next "Move to next item")
    (rexel-sidebar-previous "Move to previous item")
    (rexel-sidebar-toggle-collapse "Fold or unfold host, session or group")
    (rexel-sidebar-toggle-collapse-all "Fold or unfold all sessions or groups")
    (rexel-sidebar-switch-view "Switch or cycle sidebar views (C-u to pick)")
    (rexel-sidebar-next-attention "Jump to next item needing attention")
    (rexel-sidebar-close-block "Close terminal block")
    (revert-buffer "Refresh hosts and sessions")
    (rexel-sidebar-help "Show this help")
    (quit-window "Close sidebar window"))
  "Common commands listed by `rexel-sidebar-help' in display order.")

(defconst rexel-sidebar--hosts-help-commands
  '((rexel-sidebar-attach "Attach to session")
    (rexel-sidebar-sync-layout "Attach and rebuild frame from session layout")
    (rexel-sidebar-detach "Detach from session")
    (rexel-sidebar-new-tab "Create a new terminal tab in session")
    (rexel-sidebar-new-session "Create a new session on host (C-u for label)")
    (rexel-sidebar-rename-session "Rename session")
    (rexel-sidebar-move-tab "Move block's tab to another session")
    (rexel-sidebar-destroy-session "Destroy session")
    (rexel-sidebar-disconnect "Disconnect from server"))
  "Hosts-view commands listed by `rexel-sidebar-help' in display order.")

(defun rexel-sidebar--keymap-entries (keymap &optional prefix)
  "Return `(KEY-DESC . CMD)' pairs from KEYMAP under optional PREFIX."
  (let (entries)
    (map-keymap
     (lambda (event def)
       (unless (mouse-event-p event)
         (let ((seq (vconcat prefix (vector event))))
           (cond
            ((keymapp def)
             (dolist (sub (rexel-sidebar--keymap-entries def seq))
               (push sub entries)))
            ((and (symbolp def) (boundp def) (keymapp (symbol-value def)))
             (dolist (sub (rexel-sidebar--keymap-entries
                           (symbol-value def) seq))
               (push sub entries)))
            ((and (symbolp def) (fboundp def) (commandp def))
             (push (cons (key-description seq) def) entries))))))
     keymap)
    (sort entries (lambda (a b) (string< (car a) (car b))))))

(defun rexel-sidebar--command-summary (cmd)
  "Return the first line of CMD's docstring, or its symbol name."
  (let ((doc (documentation cmd t)))
    (if (and (stringp doc) (not (string-empty-p doc)))
        (car (split-string doc "\n"))
      (symbol-name cmd))))

(defun rexel-sidebar--print-help-list (commands keymap)
  "Print key descriptions from KEYMAP for COMMANDS in `rexel-sidebar-help'."
  (pcase-dolist (`(,cmd ,desc) commands)
    (when-let* ((keys (seq-remove
                       (lambda (k) (and (> (length k) 0)
                                        (mouse-event-p (aref k 0))))
                       (where-is-internal cmd (list keymap)))))
      (princ (format "  %-10s %s\n"
                     (key-description (car keys))
                     desc)))))

(defun rexel-sidebar-help ()
  "Display a concise summary of `rexel-sidebar-mode' key bindings."
  (interactive)
  (let* ((view rexel-sidebar--rendered-view)
         (vmap (and view (plist-get (cdr view) :keymap)))
         (vname (and view (or (plist-get (cdr view) :name)
                              (symbol-name (car view)))))
         (ventries (and (keymapp vmap)
                        (rexel-sidebar--keymap-entries vmap))))
    (help-setup-xref (list #'rexel-sidebar-help) (called-interactively-p 'interactive))
    (with-help-window (help-buffer)
      (princ "Rex sidebar keys\n\n")
      (rexel-sidebar--print-help-list
       rexel-sidebar--help-commands rexel-sidebar-mode-map)
      (cond
       ((null view)
        (princ "\nHosts view keys\n\n")
        (rexel-sidebar--print-help-list
         rexel-sidebar--hosts-help-commands rexel-sidebar-hosts-map))
       (ventries
        (princ (format "\n%s view keys\n\n" vname))
        (pcase-dolist (`(,key . ,cmd) ventries)
          (princ (format "  %-10s %s\n"
                         key (rexel-sidebar--command-summary cmd)))))))))


;;; Mode and entry points

(defvar rexel-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "n") #'rexel-sidebar-next)
    (define-key map (kbd "p") #'rexel-sidebar-previous)
    (define-key map (kbd "RET") #'rexel-sidebar-activate)
    (define-key map (kbd "SPC") #'rexel-sidebar-peek)
    (define-key map (kbd "s") #'rexel-sidebar-split)
    (define-key map (kbd "TAB") #'rexel-sidebar-toggle-collapse)
    (define-key map (kbd "<backtab>") #'rexel-sidebar-toggle-collapse-all)
    (define-key map (kbd "S-TAB") #'rexel-sidebar-toggle-collapse-all)
    (define-key map (kbd "x") #'rexel-sidebar-close-block)
    (define-key map (kbd "!") #'rexel-sidebar-next-attention)
    (define-key map (kbd "v") #'rexel-sidebar-switch-view)
    (define-key map (kbd "?") #'rexel-sidebar-help)
    map)
  "Base keymap for `rexel-sidebar-mode', active in all views.")

(defvar rexel-sidebar-hosts-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "=") #'rexel-sidebar-sync-layout)
    (define-key map (kbd "c") #'rexel-sidebar-new-tab)
    (define-key map (kbd "N") #'rexel-sidebar-new-session)
    (define-key map (kbd "a") #'rexel-sidebar-attach)
    (define-key map (kbd "d") #'rexel-sidebar-detach)
    (define-key map (kbd "$") #'rexel-sidebar-rename-session)
    (define-key map (kbd "m") #'rexel-sidebar-move-tab)
    (define-key map (kbd "K") #'rexel-sidebar-destroy-session)
    (define-key map (kbd "D") #'rexel-sidebar-disconnect)
    map)
  "Keymap overlaid on `rexel-sidebar-mode-map' in the `hosts' view.")

(defun rexel-sidebar--host-attached-p (host)
  "Return non-nil if Emacs is attached to any session on HOST."
  (or (seq-some (lambda (buf) (equal (rexel-host buf) host))
                (rexel-block-buffers))
      (when-let* ((data (gethash host rexel-sidebar--data)))
        (seq-some (lambda (s) (rexel-attached-p host (car s)))
                  (rexel-sidebar--server-sessions data)))))

(defun rexel-sidebar--disconnect-idle-hosts (hosts)
  "Disconnect each host in HOSTS that has no attached sessions."
  (dolist (host hosts)
    (when (and (rexel-sidebar--connected-p host)
               (not (rexel-sidebar--host-attached-p host)))
      (rexel-disconnect host))))

(defun rexel-sidebar--cleanup ()
  "Tear down hooks, timers and cached snapshots when the sidebar is killed."
  (let ((idle-hosts
         (when rexel-sidebar-disconnect-on-kill
           (seq-remove #'rexel-sidebar--host-attached-p
                       (rexel-connected-hosts)))))
    (remove-hook 'rexel-event-functions #'rexel-sidebar--on-server-event)
    (remove-hook 'rexel-connection-functions #'rexel-sidebar--on-connection)
    (remove-hook 'rexel-block-mode-hook #'rexel-sidebar--schedule-render)
    (remove-hook 'ghostel-program-status-functions #'rexel-sidebar--on-program-status)
    (remove-hook 'window-selection-change-functions
                 #'rexel-sidebar--on-window-change)
    (when rexel-sidebar--render-timer
      (cancel-timer rexel-sidebar--render-timer)
      (setq rexel-sidebar--render-timer nil))
    (setq rexel-sidebar--attention-run nil)
    (clrhash rexel-sidebar--data)
    (clrhash rexel-sidebar--conn-state)
    (clrhash rexel-sidebar--conn-errors)
    (when idle-hosts
      ;; `rexel-disconnect' waits for server answers; defer off kill-buffer-hook.
      (run-at-time 0 nil #'rexel-sidebar--disconnect-idle-hosts idle-hosts))))

(defun rexel-sidebar--quiet-display ()
  "Disable line numbers and wrapping in the sidebar buffer."
  (when (derived-mode-p 'rexel-sidebar-mode)
    (when (fboundp 'display-line-numbers-mode)
      (display-line-numbers-mode -1))
    (when (bound-and-true-p visual-line-mode)
      (visual-line-mode -1))
    (setq-local truncate-lines t)))

(define-derived-mode rexel-sidebar-mode special-mode "Rex"
  "Major mode for listing Rex hosts, sessions and terminal blocks."
  (setq-local truncate-lines t
              cursor-in-non-selected-windows nil
              revert-buffer-function #'rexel-sidebar--revert)
  (use-local-map (make-composed-keymap rexel-sidebar-hosts-map
                                       rexel-sidebar-mode-map))
  (add-hook 'after-change-major-mode-hook #'rexel-sidebar--quiet-display 90 t)
  (rexel-sidebar--quiet-display)
  (add-hook 'kill-buffer-hook #'rexel-sidebar--cleanup nil t)
  (add-hook 'rexel-event-functions #'rexel-sidebar--on-server-event)
  (add-hook 'rexel-connection-functions #'rexel-sidebar--on-connection)
  (add-hook 'rexel-block-mode-hook #'rexel-sidebar--schedule-render)
  (add-hook 'ghostel-program-status-functions #'rexel-sidebar--on-program-status)
  (add-hook 'window-selection-change-functions
            #'rexel-sidebar--on-window-change))

(defun rexel-sidebar--display (buffer)
  "Display BUFFER according to `rexel-sidebar-display-action'."
  (let ((action
         (pcase rexel-sidebar-display-action
           ('default nil)
           ('nil
            (let* ((vertical (memq rexel-sidebar-side '(top bottom)))
                   (size-key (if vertical 'window-height 'window-width))
                   (preserve (if vertical '(nil . t) '(t . nil))))
              `(display-buffer-in-side-window
                (side . ,rexel-sidebar-side)
                (,size-key . ,rexel-sidebar-width)
                (preserve-size . ,preserve)
                (dedicated . t)
                (window-parameters . ((no-delete-other-windows . t))))))
           (custom custom))))
    (pop-to-buffer buffer action)))

;;;###autoload
(defun rexel-sidebar ()
  "Display and focus the Rex sidebar buffer."
  (interactive)
  (let ((dir default-directory)
        (active (and (rexel-block-p) (rexel-block-id)))
        (buf (get-buffer-create rexel-sidebar-buffer-name)))
    (when active
      (setq rexel-sidebar--active-block active))
    (with-current-buffer buf
      (unless (derived-mode-p 'rexel-sidebar-mode)
        (rexel-sidebar-mode))
      (setq default-directory dir)
      (revert-buffer nil t))
    (rexel-sidebar--display buf)))

;;;###autoload
(defun rexel-sidebar-toggle ()
  "Toggle visibility of the Rex sidebar window."
  (interactive)
  (if-let* ((buf (get-buffer rexel-sidebar-buffer-name))
            (win (get-buffer-window buf)))
      (delete-window win)
    (rexel-sidebar)))

;;;###autoload
(defun rexel-sidebar-toggle-focus ()
  "Toggle focus between the Rex sidebar and the most recent main window."
  (interactive)
  (if (equal (buffer-name) rexel-sidebar-buffer-name)
      (let ((main (rexel-sidebar--main-window)))
        (if (and (window-live-p main) (not (eq main (selected-window))))
            (select-window main)
          (user-error "No main window to switch to")))
    (rexel-sidebar)))

(defun rexel-sidebar-unload-function ()
  "Tear down `rexel-sidebar' buffers, hooks and timers for `unload-feature'."
  (when-let* ((buf (get-buffer rexel-sidebar-buffer-name)))
    (kill-buffer buf))
  (rexel-sidebar--cleanup)
  nil)

(defun rexel-sidebar--migrate-on-reload ()
  "Migrate cached server records, options, keymap and hooks after a hot reload."
  (rexel-sidebar--migrate-data)
  (when (and (boundp 'rexel-sidebar-block-display-action)
             (equal rexel-sidebar-block-display-action
                    '(display-buffer-use-some-window
                      (inhibit-same-window . t)))
             (not (or (get 'rexel-sidebar-block-display-action 'saved-value)
                      (get 'rexel-sidebar-block-display-action 'customized-value)
                      (get 'rexel-sidebar-block-display-action 'theme-value))))
    (setq rexel-sidebar-block-display-action
          '(rexel-sidebar--display-in-main-window)))
  (when (boundp 'rexel-sidebar-mode-map)
    (dolist (binding `(("SPC" . ,#'rexel-sidebar-peek)
                       ("s"   . ,#'rexel-sidebar-split)
                       ("v"   . ,#'rexel-sidebar-switch-view)
                       ("?"   . ,#'rexel-sidebar-help)))
      (unless (lookup-key rexel-sidebar-mode-map (kbd (car binding)))
        (define-key rexel-sidebar-mode-map (kbd (car binding)) (cdr binding))))
    ;; Move host/session-only defaults out of the base map on hot reload.
    (dolist (binding `(("=" . ,#'rexel-sidebar-sync-layout)
                       ("c" . ,#'rexel-sidebar-new-tab)
                       ("N" . ,#'rexel-sidebar-new-session)
                       ("a" . ,#'rexel-sidebar-attach)
                       ("d" . ,#'rexel-sidebar-detach)
                       ("$" . ,#'rexel-sidebar-rename-session)
                       ("m" . ,#'rexel-sidebar-move-tab)
                       ("K" . ,#'rexel-sidebar-destroy-session)
                       ("D" . ,#'rexel-sidebar-disconnect)))
      (when (eq (lookup-key rexel-sidebar-mode-map (kbd (car binding)))
                (cdr binding))
        (define-key rexel-sidebar-mode-map (kbd (car binding)) nil))))
  (when (get-buffer rexel-sidebar-buffer-name)
    (remove-hook 'ghostel-program-status-functions
                 #'rexel-sidebar--schedule-render)
    (add-hook 'ghostel-program-status-functions
              #'rexel-sidebar--on-program-status)))

(when (featurep 'rexel-sidebar)
  (rexel-sidebar--migrate-on-reload))

(provide 'rexel-sidebar)

;;; rexel-sidebar.el ends here
