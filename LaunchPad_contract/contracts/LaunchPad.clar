;; LaunchPad - Startup Funding Escrow
;;
;; Investor capital is held in escrow and released to founders only when
;; verified milestones are approved. Backers stay protected; founders get
;; funded incrementally as they deliver.
;;
;; Roles
;;   - contract-owner : deploys contract, acts as platform admin
;;   - founder        : creates a campaign and receives released funds
;;   - investor       : backs a campaign by contributing STX
;;   - arbiter        : trusted third party that verifies milestone completion
;;
;; High-level flow
;;   1. Founder creates a campaign with a list of milestones and a deadline.
;;   2. Investors back the campaign before the deadline.
;;   3. If the funding goal is reached the campaign is "active".
;;   4. Founder submits milestone completion; arbiter approves or rejects it.
;;   5. On approval the proportional share of escrow is released to founder.
;;   6. If the goal is never reached, or the campaign is cancelled, investors
;;      can reclaim their contributions.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-FOUNDER           (err u101))
(define-constant ERR-NOT-ARBITER           (err u102))
(define-constant ERR-NOT-INVESTOR          (err u103))
(define-constant ERR-CAMPAIGN-NOT-FOUND    (err u104))
(define-constant ERR-CAMPAIGN-ACTIVE       (err u105))
(define-constant ERR-CAMPAIGN-NOT-ACTIVE   (err u106))
(define-constant ERR-CAMPAIGN-CLOSED       (err u107))
(define-constant ERR-CAMPAIGN-NOT-CLOSED   (err u108))
(define-constant ERR-FUNDING-GOAL-MET      (err u109))
(define-constant ERR-FUNDING-GOAL-NOT-MET  (err u110))
(define-constant ERR-DEADLINE-PASSED       (err u111))
(define-constant ERR-DEADLINE-NOT-PASSED   (err u112))
(define-constant ERR-MILESTONE-NOT-FOUND   (err u113))
(define-constant ERR-MILESTONE-DONE        (err u114))
(define-constant ERR-MILESTONE-NOT-PENDING (err u115))
(define-constant ERR-ZERO-AMOUNT           (err u116))
(define-constant ERR-ZERO-GOAL             (err u117))
(define-constant ERR-BAD-MILESTONE-COUNT   (err u118))
(define-constant ERR-ALREADY-BACKED        (err u119))
(define-constant ERR-NOTHING-TO-REFUND     (err u120))
(define-constant ERR-ALREADY-REFUNDED      (err u121))
(define-constant ERR-TRANSFER-FAILED       (err u122))
(define-constant ERR-SELF-FUND             (err u123))

;; Campaign status values stored as uint
;;   u0 = OPEN      (accepting contributions)
;;   u1 = ACTIVE    (goal met, milestones in progress)
;;   u2 = SUCCEEDED (all milestones approved, fully funded)
;;   u3 = FAILED    (deadline passed without reaching goal)
;;   u4 = CANCELLED (founder or owner cancelled before goal met)

(define-constant STATUS-OPEN      u0)
(define-constant STATUS-ACTIVE    u1)
(define-constant STATUS-SUCCEEDED u2)
(define-constant STATUS-FAILED    u3)
(define-constant STATUS-CANCELLED u4)

;; Milestone status values
;;   u0 = PENDING    (not yet submitted)
;;   u1 = SUBMITTED  (founder claimed completion, awaiting arbiter)
;;   u2 = APPROVED   (arbiter confirmed, funds released)
;;   u3 = REJECTED   (arbiter rejected; founder may resubmit)

(define-constant MS-PENDING   u0)
(define-constant MS-SUBMITTED u1)
(define-constant MS-APPROVED  u2)
(define-constant MS-REJECTED  u3)

;; Maximum milestones per campaign
(define-constant MAX-MILESTONES u10)

;; ---------------------------------------------------------------------------
;; Data structures
;; ---------------------------------------------------------------------------

(define-data-var campaign-nonce uint u0)

;; Core campaign record
(define-map campaigns
  { campaign-id: uint }
  {
    founder:           principal,
    arbiter:           principal,
    title:             (string-ascii 80),
    description:       (string-ascii 256),
    funding-goal:      uint,          ;; in micro-STX
    total-raised:      uint,
    escrowed:          uint,          ;; remaining locked amount
    released:          uint,          ;; total paid to founder so far
    milestone-count:   uint,
    milestones-done:   uint,
    deadline:          uint,          ;; stacks block height
    status:            uint,
    created-at:        uint
  }
)

;; Per-milestone data (campaign-id x milestone-index -> record)
(define-map milestones
  { campaign-id: uint, milestone-index: uint }
  {
    title:        (string-ascii 80),
    description:  (string-ascii 256),
    pct-release:  uint,   ;; integer percentage 1-100 of total raised
    status:       uint,
    submitted-at: uint,
    approved-at:  uint
  }
)

;; Investor contributions per campaign
(define-map contributions
  { campaign-id: uint, investor: principal }
  {
    amount:    uint,
    refunded:  bool
  }
)

;; Total contributions per investor across all campaigns (informational)
(define-map investor-total
  { investor: principal }
  { total: uint }
)

;; ---------------------------------------------------------------------------
;; Read-only helpers
;; ---------------------------------------------------------------------------

(define-read-only (get-campaign (campaign-id uint))
  (map-get? campaigns { campaign-id: campaign-id })
)

(define-read-only (get-milestone (campaign-id uint) (milestone-index uint))
  (map-get? milestones { campaign-id: campaign-id, milestone-index: milestone-index })
)

(define-read-only (get-contribution (campaign-id uint) (investor principal))
  (map-get? contributions { campaign-id: campaign-id, investor: investor })
)

(define-read-only (get-campaign-count)
  (var-get campaign-nonce)
)

(define-read-only (is-campaign-open (campaign-id uint))
  (match (map-get? campaigns { campaign-id: campaign-id })
    c (is-eq (get status c) STATUS-OPEN)
    false
  )
)

(define-read-only (is-campaign-active (campaign-id uint))
  (match (map-get? campaigns { campaign-id: campaign-id })
    c (is-eq (get status c) STATUS-ACTIVE)
    false
  )
)

;; Compute how many micro-STX correspond to pct-release of total-raised
(define-private (compute-release-amount (total-raised uint) (pct-release uint))
  (/ (* total-raised pct-release) u100)
)

;; ---------------------------------------------------------------------------
;; Campaign creation
;; ---------------------------------------------------------------------------

;; Create a new campaign.
;;
;; Parameters
;;   title            - short human-readable name
;;   description      - brief description
;;   funding-goal     - minimum STX (in uSTX) to activate the campaign
;;   deadline         - block height after which open campaigns fail
;;   arbiter          - principal who will verify milestones
;;   milestone-titles - list of milestone titles  (up to 10)
;;   milestone-descs  - list of milestone descriptions
;;   milestone-pcts   - list of integer percentages that must sum to 100
;;
;; Returns the new campaign-id.

(define-public (create-campaign
    (title           (string-ascii 80))
    (description     (string-ascii 256))
    (funding-goal    uint)
    (deadline        uint)
    (arbiter         principal)
    (milestone-titles (list 10 (string-ascii 80)))
    (milestone-descs  (list 10 (string-ascii 256)))
    (milestone-pcts   (list 10 uint))
  )
  (let
    (
      (campaign-id   (+ (var-get campaign-nonce) u1))
      (ms-count      (len milestone-titles))
      (pct-sum       (fold + milestone-pcts u0))
    )
    ;; Validations
    (asserts! (> funding-goal u0)              ERR-ZERO-GOAL)
    (asserts! (> deadline stacks-block-height) ERR-DEADLINE-PASSED)
    (asserts! (> ms-count u0)                  ERR-BAD-MILESTONE-COUNT)
    (asserts! (<= ms-count MAX-MILESTONES)     ERR-BAD-MILESTONE-COUNT)
    (asserts! (is-eq ms-count (len milestone-descs)) ERR-BAD-MILESTONE-COUNT)
    (asserts! (is-eq ms-count (len milestone-pcts))  ERR-BAD-MILESTONE-COUNT)
    (asserts! (is-eq pct-sum u100)             ERR-BAD-MILESTONE-COUNT)
    (asserts! (not (is-eq tx-sender arbiter))  ERR-SELF-FUND)

    ;; Persist campaign
    (map-set campaigns { campaign-id: campaign-id }
      {
        founder:         tx-sender,
        arbiter:         arbiter,
        title:           title,
        description:     description,
        funding-goal:    funding-goal,
        total-raised:    u0,
        escrowed:        u0,
        released:        u0,
        milestone-count: ms-count,
        milestones-done: u0,
        deadline:        deadline,
        status:          STATUS-OPEN,
        created-at:      stacks-block-height
      }
    )

    ;; Persist milestones using fold over fixed index list
    (fold store-milestone
      (list u0 u1 u2 u3 u4 u5 u6 u7 u8 u9)
      {
        campaign-id:      campaign-id,
        ms-count:         ms-count,
        titles:           milestone-titles,
        descs:            milestone-descs,
        pcts:             milestone-pcts
      }
    )

    (var-set campaign-nonce campaign-id)
    (ok campaign-id)
  )
)

;; Helper used by fold to store each milestone record
(define-private (store-milestone
    (index uint)
    (acc   { campaign-id: uint, ms-count: uint,
             titles: (list 10 (string-ascii 80)),
             descs:  (list 10 (string-ascii 256)),
             pcts:   (list 10 uint) })
  )
  (let
    (
      (campaign-id (get campaign-id acc))
      (ms-count    (get ms-count acc))
    )
    (if (< index ms-count)
      (match (element-at (get titles acc) index)
        t-val
          (match (element-at (get descs acc) index)
            d-val
              (match (element-at (get pcts acc) index)
                p-val
                  (begin
                    (map-set milestones
                      { campaign-id: campaign-id, milestone-index: index }
                      {
                        title:        t-val,
                        description:  d-val,
                        pct-release:  p-val,
                        status:       MS-PENDING,
                        submitted-at: u0,
                        approved-at:  u0
                      }
                    )
                    acc
                  )
                acc
              )
            acc
          )
        acc
      )
      acc
    )
  )
)

;; ---------------------------------------------------------------------------
;; Investing
;; ---------------------------------------------------------------------------

;; Back a campaign with STX. Funds are held in the contract until released
;; or refunded. Each investor can back a campaign only once.

(define-public (invest (campaign-id uint) (amount uint))
  (let
    (
      (c (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                  ERR-CAMPAIGN-NOT-FOUND))
    )
    (asserts! (> amount u0)                               ERR-ZERO-AMOUNT)
    (asserts! (is-eq (get status c) STATUS-OPEN)          ERR-CAMPAIGN-NOT-ACTIVE)
    (asserts! (<= stacks-block-height (get deadline c))   ERR-DEADLINE-PASSED)
    (asserts! (not (is-eq tx-sender (get founder c)))     ERR-SELF-FUND)
    ;; One contribution entry per investor per campaign
    (asserts! (is-none (map-get? contributions
                         { campaign-id: campaign-id, investor: tx-sender }))
              ERR-ALREADY-BACKED)

    ;; Transfer STX from investor to this contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))

    ;; Record contribution
    (map-set contributions
      { campaign-id: campaign-id, investor: tx-sender }
      { amount: amount, refunded: false }
    )

    ;; Update running total for the investor
    (match (map-get? investor-total { investor: tx-sender })
      existing (map-set investor-total { investor: tx-sender }
                  { total: (+ (get total existing) amount) })
      (map-set investor-total { investor: tx-sender } { total: amount })
    )

    (let ((new-raised (+ (get total-raised c) amount)))
      (if (>= new-raised (get funding-goal c))
        ;; Goal met - activate campaign
        (map-set campaigns { campaign-id: campaign-id }
          (merge c { total-raised: new-raised,
                     escrowed:     (+ (get escrowed c) amount),
                     status:       STATUS-ACTIVE })
        )
        ;; Goal not yet met - stay OPEN
        (map-set campaigns { campaign-id: campaign-id }
          (merge c { total-raised: new-raised,
                     escrowed:     (+ (get escrowed c) amount) })
        )
      )
    )

    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Milestone management (founder + arbiter)
;; ---------------------------------------------------------------------------

;; Founder signals that a milestone has been completed.
(define-public (submit-milestone (campaign-id uint) (milestone-index uint))
  (let
    (
      (c  (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                   ERR-CAMPAIGN-NOT-FOUND))
      (ms (unwrap! (map-get? milestones
                     { campaign-id: campaign-id,
                       milestone-index: milestone-index })
                   ERR-MILESTONE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get founder c))          ERR-NOT-FOUNDER)
    (asserts! (is-eq (get status c) STATUS-ACTIVE)       ERR-CAMPAIGN-NOT-ACTIVE)
    ;; Allow submission from PENDING or REJECTED state
    (asserts! (or (is-eq (get status ms) MS-PENDING)
                  (is-eq (get status ms) MS-REJECTED))   ERR-MILESTONE-NOT-PENDING)

    (map-set milestones
      { campaign-id: campaign-id, milestone-index: milestone-index }
      (merge ms { status: MS-SUBMITTED, submitted-at: stacks-block-height })
    )
    (ok true)
  )
)

;; Arbiter approves a submitted milestone and releases the corresponding funds.
(define-public (approve-milestone (campaign-id uint) (milestone-index uint))
  (let
    (
      (c  (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                   ERR-CAMPAIGN-NOT-FOUND))
      (ms (unwrap! (map-get? milestones
                     { campaign-id: campaign-id,
                       milestone-index: milestone-index })
                   ERR-MILESTONE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get arbiter c))        ERR-NOT-ARBITER)
    (asserts! (is-eq (get status c) STATUS-ACTIVE)     ERR-CAMPAIGN-NOT-ACTIVE)
    (asserts! (is-eq (get status ms) MS-SUBMITTED)     ERR-MILESTONE-NOT-PENDING)

    (let
      (
        (release-amount (compute-release-amount
                           (get total-raised c)
                           (get pct-release ms)))
        (new-escrowed   (- (get escrowed c) release-amount))
        (new-released   (+ (get released c) release-amount))
        (new-done       (+ (get milestones-done c) u1))
        (all-done       (is-eq new-done (get milestone-count c)))
      )
      ;; Update milestone record
      (map-set milestones
        { campaign-id: campaign-id, milestone-index: milestone-index }
        (merge ms { status: MS-APPROVED, approved-at: stacks-block-height })
      )

      ;; Transfer released amount to founder
      (try!
        (as-contract
          (stx-transfer? release-amount tx-sender (get founder c))
        )
      )

      ;; Update campaign totals and promote status if complete
      (map-set campaigns { campaign-id: campaign-id }
        (merge c
          {
            escrowed:        new-escrowed,
            released:        new-released,
            milestones-done: new-done,
            status:          (if all-done STATUS-SUCCEEDED STATUS-ACTIVE)
          }
        )
      )
      (ok release-amount)
    )
  )
)

;; Arbiter rejects a submitted milestone. Founder may resubmit later.
(define-public (reject-milestone (campaign-id uint) (milestone-index uint))
  (let
    (
      (c  (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                   ERR-CAMPAIGN-NOT-FOUND))
      (ms (unwrap! (map-get? milestones
                     { campaign-id: campaign-id,
                       milestone-index: milestone-index })
                   ERR-MILESTONE-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender (get arbiter c))    ERR-NOT-ARBITER)
    (asserts! (is-eq (get status c) STATUS-ACTIVE) ERR-CAMPAIGN-NOT-ACTIVE)
    (asserts! (is-eq (get status ms) MS-SUBMITTED) ERR-MILESTONE-NOT-PENDING)

    (map-set milestones
      { campaign-id: campaign-id, milestone-index: milestone-index }
      (merge ms { status: MS-REJECTED })
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Campaign lifecycle management
;; ---------------------------------------------------------------------------

;; Mark an OPEN campaign as FAILED once its deadline has passed without
;; reaching the funding goal. Anyone can call this.
(define-public (mark-failed (campaign-id uint))
  (let
    (
      (c (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                  ERR-CAMPAIGN-NOT-FOUND))
    )
    (asserts! (is-eq (get status c) STATUS-OPEN)          ERR-CAMPAIGN-NOT-ACTIVE)
    (asserts! (> stacks-block-height (get deadline c))    ERR-DEADLINE-NOT-PASSED)

    (map-set campaigns { campaign-id: campaign-id }
      (merge c { status: STATUS-FAILED })
    )
    (ok true)
  )
)

;; Founder or contract-owner can cancel an OPEN campaign (before goal is met).
(define-public (cancel-campaign (campaign-id uint))
  (let
    (
      (c (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                  ERR-CAMPAIGN-NOT-FOUND))
    )
    (asserts! (or (is-eq tx-sender (get founder c))
                  (is-eq tx-sender CONTRACT-OWNER))   ERR-NOT-FOUNDER)
    (asserts! (is-eq (get status c) STATUS-OPEN)      ERR-CAMPAIGN-ACTIVE)

    (map-set campaigns { campaign-id: campaign-id }
      (merge c { status: STATUS-CANCELLED })
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Refunds
;; ---------------------------------------------------------------------------

;; Investor reclaims their full contribution after a FAILED or CANCELLED
;; (pre-activation) campaign.
(define-public (refund (campaign-id uint))
  (let
    (
      (c    (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                     ERR-CAMPAIGN-NOT-FOUND))
      (contribution (unwrap! (map-get? contributions
                               { campaign-id: campaign-id,
                                 investor: tx-sender })
                             ERR-NOT-INVESTOR))
    )
    ;; Only allow refunds when campaign has failed or been cancelled
    (asserts! (or (is-eq (get status c) STATUS-FAILED)
                  (is-eq (get status c) STATUS-CANCELLED)) ERR-CAMPAIGN-ACTIVE)
    (asserts! (not (get refunded contribution))            ERR-ALREADY-REFUNDED)
    (asserts! (> (get amount contribution) u0)             ERR-NOTHING-TO-REFUND)

    (let ((refund-amount (get amount contribution)))
      ;; Mark as refunded before transfer (re-entrancy guard)
      (map-set contributions
        { campaign-id: campaign-id, investor: tx-sender }
        (merge contribution { refunded: true })
      )

      ;; Transfer back to investor
      (try!
        (as-contract
          (stx-transfer? refund-amount tx-sender tx-sender)
        )
      )

      ;; Update escrow balance
      (map-set campaigns { campaign-id: campaign-id }
        (merge c { escrowed: (- (get escrowed c) refund-amount) })
      )
      (ok refund-amount)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Admin / emergency
;; ---------------------------------------------------------------------------

;; Owner can force-cancel an OPEN or ACTIVE campaign in extreme circumstances,
;; setting status to CANCELLED so investors can claim refunds on remaining
;; escrowed funds. Any already-released funds stay with the founder.
(define-public (emergency-cancel (campaign-id uint))
  (let
    (
      (c (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                  ERR-CAMPAIGN-NOT-FOUND))
    )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (or (is-eq (get status c) STATUS-OPEN)
                  (is-eq (get status c) STATUS-ACTIVE)) ERR-CAMPAIGN-CLOSED)

    (map-set campaigns { campaign-id: campaign-id }
      (merge c { status: STATUS-CANCELLED })
    )
    (ok true)
  )
)

;; Investor refund after an emergency cancel of an ACTIVE campaign.
;; Refund is proportional to remaining escrowed funds (some may have been
;; released to the founder already for completed milestones).
(define-public (emergency-refund (campaign-id uint))
  (let
    (
      (c    (unwrap! (map-get? campaigns { campaign-id: campaign-id })
                     ERR-CAMPAIGN-NOT-FOUND))
      (contribution (unwrap! (map-get? contributions
                               { campaign-id: campaign-id,
                                 investor: tx-sender })
                             ERR-NOT-INVESTOR))
    )
    (asserts! (is-eq (get status c) STATUS-CANCELLED)  ERR-CAMPAIGN-NOT-CLOSED)
    (asserts! (not (get refunded contribution))         ERR-ALREADY-REFUNDED)
    (asserts! (> (get amount contribution) u0)          ERR-NOTHING-TO-REFUND)

    (let
      (
        (investor-share  (get amount contribution))
        (total-raised    (get total-raised c))
        (escrowed        (get escrowed c))
        ;; Pro-rata share of remaining escrow based on original contribution
        (pro-rata        (if (> total-raised u0)
                           (/ (* escrowed investor-share) total-raised)
                           u0))
      )
      (asserts! (> pro-rata u0) ERR-NOTHING-TO-REFUND)

      (map-set contributions
        { campaign-id: campaign-id, investor: tx-sender }
        (merge contribution { refunded: true })
      )

      (try!
        (as-contract
          (stx-transfer? pro-rata tx-sender tx-sender)
        )
      )

      (map-set campaigns { campaign-id: campaign-id }
        (merge c { escrowed: (- (get escrowed c) pro-rata) })
      )
      (ok pro-rata)
    )
  )
)
