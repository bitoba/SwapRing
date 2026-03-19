;; SwapRing - DEX Operator Reliability Benchmark
;; Tracks operator uptime, order-fill quality, and upgrade discipline
;; across registered DEX operators on the Stacks blockchain.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER          (err u100))
(define-constant ERR-NOT-AUTHORIZED     (err u101))
(define-constant ERR-ALREADY-REGISTERED (err u102))
(define-constant ERR-NOT-REGISTERED     (err u103))
(define-constant ERR-INVALID-SCORE      (err u104))
(define-constant ERR-INVALID-PARAM      (err u105))
(define-constant ERR-ALREADY-ACTIVE     (err u106))
(define-constant ERR-ALREADY-PAUSED     (err u107))
(define-constant ERR-EPOCH-OPEN         (err u108))
(define-constant ERR-NO-EPOCH           (err u109))
(define-constant ERR-EPOCH-CLOSED       (err u110))
(define-constant ERR-DUPLICATE-REPORT   (err u111))
(define-constant ERR-BOND-TOO-LOW       (err u112))
(define-constant ERR-SLASH-OVERFLOW     (err u113))
(define-constant ERR-TRANSFER-FAILED    (err u114))
(define-constant ERR-NOT-SLASHABLE      (err u115))

;; Score ceiling - all scores are 0-100
(define-constant MAX-SCORE              u100)
(define-constant MIN-BOND               u1000000)   ;; 1 STX in micro-STX

;; Epoch length in Stacks blocks (~10 minutes per block, ~24 hours total)
(define-constant EPOCH-BLOCKS           u144)

;; Slash percentage for upgrade-discipline violation (basis points, 100 = 1%)
(define-constant SLASH-BPS              u500)       ;; 5%
(define-constant BPS-DENOM              u10000)

;; Composite score weights (must sum to 100)
(define-constant WEIGHT-UPTIME          u40)
(define-constant WEIGHT-FILL-QUALITY    u40)
(define-constant WEIGHT-UPGRADE-DISC    u20)

;; ============================================================
;; DATA MAPS & VARS
;; ============================================================

;; Global contract state
(define-data-var contract-paused bool false)
(define-data-var epoch-counter   uint u0)

;; Registered DEX operators
(define-map operators
  principal
  {
    name:                    (string-ascii 64),
    registered-at:           uint,              ;; stacks-block-height at registration
    active:                  bool,
    bond:                    uint,              ;; micro-STX posted as collateral
    cumulative-uptime:       uint,              ;; sum of uptime scores across epochs
    cumulative-fill-quality: uint,
    cumulative-upgrade-disc: uint,
    epoch-count:             uint,              ;; number of epochs with a score report
    slashed-total:           uint               ;; total micro-STX slashed to date
  }
)

;; Approved score reporters (oracle addresses or governance multisig)
(define-map reporters principal bool)

;; Epoch metadata
(define-map epochs
  uint  ;; epoch-id
  {
    start-block:  uint,
    end-block:    uint,
    open:         bool,
    report-count: uint
  }
)

;; Per-epoch, per-operator score report
(define-map epoch-operator-scores
  { epoch-id: uint, operator: principal }
  {
    uptime:       uint,       ;; 0-100
    fill-quality: uint,       ;; 0-100
    upgrade-disc: uint,       ;; 0-100
    reported-by:  principal,
    reported-at:  uint        ;; stacks-block-height
  }
)

;; Tracks whether a report was already filed for a given epoch+operator pair
(define-map epoch-operator-reported
  { epoch-id: uint, operator: principal }
  bool
)

;; Upgrade proposals: one pending proposal per operator at a time
(define-map upgrade-proposals
  principal
  {
    proposed-at:  uint,    ;; stacks-block-height
    description:  (string-ascii 256),
    applied:      bool,
    applied-at:   uint
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-reporter)
  (default-to false (map-get? reporters tx-sender))
)

(define-private (is-registered (operator principal))
  (is-some (map-get? operators operator))
)

(define-private (assert-not-paused)
  (if (var-get contract-paused)
    (err u199)
    (ok true)
  )
)

;; Weighted composite score from three 0-100 components
(define-private (composite-score
    (uptime        uint)
    (fill-quality  uint)
    (upgrade-disc  uint))
  (/ (+ (* uptime       WEIGHT-UPTIME)
        (* fill-quality WEIGHT-FILL-QUALITY)
        (* upgrade-disc WEIGHT-UPGRADE-DISC))
     u100)
)

;; Safe subtraction: returns 0 when b > a to avoid underflow
(define-private (safe-sub (a uint) (b uint))
  (if (>= a b) (- a b) u0)
)

;; ============================================================
;; OWNER ADMINISTRATION
;; ============================================================

;; Pause or unpause the contract - halts all state-changing operations
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (if paused
      (asserts! (not (var-get contract-paused)) ERR-ALREADY-PAUSED)
      (asserts! (var-get contract-paused)       ERR-ALREADY-ACTIVE)
    )
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Grant or revoke score-reporter privileges
(define-public (set-reporter (reporter principal) (approved bool))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set reporters reporter approved)
    (ok approved)
  )
)

;; ============================================================
;; EPOCH MANAGEMENT
;; ============================================================

;; Open a new scoring epoch; only one epoch may be open at a time
(define-public (open-epoch)
  (let (
    (epoch-id     (+ (var-get epoch-counter) u1))
    (current-block stacks-block-height)
  )
    (try! (assert-not-paused))
    (asserts! (is-owner) ERR-NOT-OWNER)
    ;; Ensure the previous epoch (if any) is already closed
    (match (map-get? epochs (var-get epoch-counter))
      prev-epoch (asserts! (not (get open prev-epoch)) ERR-EPOCH-OPEN)
      true  ;; no previous epoch exists - safe to open the first one
    )
    (map-set epochs epoch-id {
      start-block:  current-block,
      end-block:    (+ current-block EPOCH-BLOCKS),
      open:         true,
      report-count: u0
    })
    (var-set epoch-counter epoch-id)
    (ok epoch-id)
  )
)

;; Close the current open epoch; no new reports accepted after this
(define-public (close-epoch)
  (let (
    (epoch-id (var-get epoch-counter))
  )
    (try! (assert-not-paused))
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (> epoch-id u0) ERR-NO-EPOCH)
    (match (map-get? epochs epoch-id)
      epoch-data
        (begin
          (asserts! (get open epoch-data) ERR-EPOCH-CLOSED)
          (map-set epochs epoch-id (merge epoch-data { open: false }))
          (ok epoch-id)
        )
      ERR-NO-EPOCH
    )
  )
)

(define-read-only (get-epoch (epoch-id uint))
  (map-get? epochs epoch-id)
)

(define-read-only (get-current-epoch-id)
  (var-get epoch-counter)
)

;; ============================================================
;; OPERATOR REGISTRATION
;; ============================================================

;; Register as a DEX operator; requires posting MIN-BOND as collateral
(define-public (register-operator (name (string-ascii 64)))
  (begin
    (try! (assert-not-paused))
    (asserts! (not (is-registered tx-sender)) ERR-ALREADY-REGISTERED)
    (asserts! (>= (stx-get-balance tx-sender) MIN-BOND) ERR-BOND-TOO-LOW)
    (try! (stx-transfer? MIN-BOND tx-sender (as-contract tx-sender)))
    (map-set operators tx-sender {
      name:                    name,
      registered-at:           stacks-block-height,
      active:                  true,
      bond:                    MIN-BOND,
      cumulative-uptime:       u0,
      cumulative-fill-quality: u0,
      cumulative-upgrade-disc: u0,
      epoch-count:             u0,
      slashed-total:           u0
    })
    (ok tx-sender)
  )
)

;; Deregister and reclaim any remaining bond
(define-public (deregister-operator)
  (begin
    (try! (assert-not-paused))
    (asserts! (is-registered tx-sender) ERR-NOT-REGISTERED)
    (let (
      (op-data       (unwrap! (map-get? operators tx-sender) ERR-NOT-REGISTERED))
      (remaining-bond (get bond op-data))
    )
      (map-delete operators tx-sender)
      (if (> remaining-bond u0)
        (try! (as-contract (stx-transfer? remaining-bond tx-sender (as-contract tx-sender))))
        true
      )
      (ok remaining-bond)
    )
  )
)

(define-read-only (get-operator (operator principal))
  (map-get? operators operator)
)

;; ============================================================
;; SCORE REPORTING
;; ============================================================

;; Approved reporter submits uptime, fill-quality, and upgrade-disc
;; scores (each 0-100) for an operator in the currently open epoch
(define-public (report-scores
    (operator      principal)
    (uptime        uint)
    (fill-quality  uint)
    (upgrade-disc  uint))
  (let (
    (epoch-id   (var-get epoch-counter))
    (report-key { epoch-id: epoch-id, operator: operator })
  )
    (try! (assert-not-paused))
    (asserts! (is-reporter)                 ERR-NOT-AUTHORIZED)
    (asserts! (is-registered operator)      ERR-NOT-REGISTERED)
    (asserts! (<= uptime       MAX-SCORE)   ERR-INVALID-SCORE)
    (asserts! (<= fill-quality MAX-SCORE)   ERR-INVALID-SCORE)
    (asserts! (<= upgrade-disc MAX-SCORE)   ERR-INVALID-SCORE)
    (asserts! (> epoch-id u0)               ERR-NO-EPOCH)
    (let (
      (epoch-data (unwrap! (map-get? epochs epoch-id)     ERR-NO-EPOCH))
      (op-data    (unwrap! (map-get? operators operator)  ERR-NOT-REGISTERED))
    )
      (asserts! (get open epoch-data) ERR-EPOCH-CLOSED)
      ;; Enforce one report per operator per epoch
      (asserts!
        (is-none (map-get? epoch-operator-reported report-key))
        ERR-DUPLICATE-REPORT
      )
      ;; Persist score record
      (map-set epoch-operator-scores report-key {
        uptime:       uptime,
        fill-quality: fill-quality,
        upgrade-disc: upgrade-disc,
        reported-by:  tx-sender,
        reported-at:  stacks-block-height
      })
      (map-set epoch-operator-reported report-key true)
      ;; Accumulate into operator lifetime stats
      (map-set operators operator (merge op-data {
        cumulative-uptime:       (+ (get cumulative-uptime op-data)       uptime),
        cumulative-fill-quality: (+ (get cumulative-fill-quality op-data) fill-quality),
        cumulative-upgrade-disc: (+ (get cumulative-upgrade-disc op-data) upgrade-disc),
        epoch-count:             (+ (get epoch-count op-data) u1)
      }))
      ;; Increment epoch report counter
      (map-set epochs epoch-id
        (merge epoch-data { report-count: (+ (get report-count epoch-data) u1) })
      )
      ;; Return the composite score for this report
      (ok (composite-score uptime fill-quality upgrade-disc))
    )
  )
)

(define-read-only (get-score-report (epoch-id uint) (operator principal))
  (map-get? epoch-operator-scores { epoch-id: epoch-id, operator: operator })
)

;; ============================================================
;; OPERATOR SCORE ANALYTICS
;; ============================================================

;; Average uptime score (0-100) across all reported epochs
(define-read-only (get-avg-uptime (operator principal))
  (match (map-get? operators operator)
    op-data
      (if (> (get epoch-count op-data) u0)
        (some (/ (get cumulative-uptime op-data) (get epoch-count op-data)))
        (some u0))
    none
  )
)

;; Average fill-quality score (0-100)
(define-read-only (get-avg-fill-quality (operator principal))
  (match (map-get? operators operator)
    op-data
      (if (> (get epoch-count op-data) u0)
        (some (/ (get cumulative-fill-quality op-data) (get epoch-count op-data)))
        (some u0))
    none
  )
)

;; Average upgrade-discipline score (0-100)
(define-read-only (get-avg-upgrade-disc (operator principal))
  (match (map-get? operators operator)
    op-data
      (if (> (get epoch-count op-data) u0)
        (some (/ (get cumulative-upgrade-disc op-data) (get epoch-count op-data)))
        (some u0))
    none
  )
)

;; Overall composite reliability score for an operator (0-100)
(define-read-only (get-reliability-score (operator principal))
  (match (map-get? operators operator)
    op-data
      (let (
        (n (get epoch-count op-data))
      )
        (if (> n u0)
          (some (composite-score
            (/ (get cumulative-uptime op-data)       n)
            (/ (get cumulative-fill-quality op-data) n)
            (/ (get cumulative-upgrade-disc op-data) n)
          ))
          (some u0)
        )
      )
    none
  )
)

;; ============================================================
;; UPGRADE DISCIPLINE TRACKING
;; ============================================================

;; Operator declares intent to upgrade by recording a proposal on-chain
(define-public (propose-upgrade (description (string-ascii 256)))
  (begin
    (try! (assert-not-paused))
    (asserts! (is-registered tx-sender) ERR-NOT-REGISTERED)
    (map-set upgrade-proposals tx-sender {
      proposed-at:  stacks-block-height,
      description:  description,
      applied:      false,
      applied-at:   u0
    })
    (ok stacks-block-height)
  )
)

;; Owner confirms that a previously proposed upgrade was applied on-chain
(define-public (confirm-upgrade-applied (operator principal))
  (begin
    (try! (assert-not-paused))
    (asserts! (is-owner)               ERR-NOT-OWNER)
    (asserts! (is-registered operator) ERR-NOT-REGISTERED)
    (match (map-get? upgrade-proposals operator)
      proposal
        (begin
          (map-set upgrade-proposals operator
            (merge proposal { applied: true, applied-at: stacks-block-height })
          )
          (ok stacks-block-height)
        )
      ERR-INVALID-PARAM
    )
  )
)

(define-read-only (get-upgrade-proposal (operator principal))
  (map-get? upgrade-proposals operator)
)

;; ============================================================
;; SLASHING
;; ============================================================

;; Slash SLASH-BPS of an operator's bond for discipline violations
;; Slashed STX is transferred to the contract owner as a penalty treasury
(define-public (slash-operator (operator principal))
  (begin
    (try! (assert-not-paused))
    (asserts! (is-owner)               ERR-NOT-OWNER)
    (asserts! (is-registered operator) ERR-NOT-REGISTERED)
    (let (
      (op-data     (unwrap! (map-get? operators operator) ERR-NOT-REGISTERED))
      (bond        (get bond op-data))
    )
      (asserts! (> bond u0) ERR-NOT-SLASHABLE)
      (let (
        (slash-amount (/ (* bond SLASH-BPS) BPS-DENOM))
        (actual-slash (if (> slash-amount bond) bond slash-amount))
        (new-bond     (safe-sub bond actual-slash))
      )
        (try! (as-contract (stx-transfer? actual-slash tx-sender CONTRACT-OWNER)))
        (map-set operators operator (merge op-data {
          bond:          new-bond,
          slashed-total: (+ (get slashed-total op-data) actual-slash)
        }))
        (ok actual-slash)
      )
    )
  )
)

;; ============================================================
;; LEADERBOARD HELPERS
;; ============================================================

;; Compare two operators; returns the principal with the higher reliability score
(define-read-only (compare-operators (op-a principal) (op-b principal))
  (let (
    (score-a (default-to u0 (get-reliability-score op-a)))
    (score-b (default-to u0 (get-reliability-score op-b)))
  )
    (if (>= score-a score-b) op-a op-b)
  )
)

;; Full summary tuple for a given operator - convenient for UI / indexer queries
(define-read-only (get-operator-summary (operator principal))
  (match (map-get? operators operator)
    op-data
      (let (
        (n           (get epoch-count op-data))
        (avg-uptime
          (if (> n u0) (/ (get cumulative-uptime op-data) n) u0))
        (avg-fill
          (if (> n u0) (/ (get cumulative-fill-quality op-data) n) u0))
        (avg-upgrade
          (if (> n u0) (/ (get cumulative-upgrade-disc op-data) n) u0))
      )
        (some {
          name:              (get name op-data),
          active:            (get active op-data),
          bond:              (get bond op-data),
          epoch-count:       n,
          avg-uptime:        avg-uptime,
          avg-fill-quality:  avg-fill,
          avg-upgrade-disc:  avg-upgrade,
          reliability-score: (composite-score avg-uptime avg-fill avg-upgrade),
          slashed-total:     (get slashed-total op-data)
        })
      )
    none
  )
)

;; ============================================================
;; CONTRACT META
;; ============================================================

(define-read-only (get-contract-info)
  {
    name:          "SwapRing",
    version:       "1.0.0",
    owner:         CONTRACT-OWNER,
    paused:        (var-get contract-paused),
    current-epoch: (var-get epoch-counter),
    min-bond:      MIN-BOND,
    epoch-blocks:  EPOCH-BLOCKS
  }
)
