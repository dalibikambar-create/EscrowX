;; EscrowX Governance Contract
;; Handles arbitrator management and dispute resolution for escrow transactions

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u401))
(define-constant ERR-ARBITRATOR-NOT-FOUND (err u404))
(define-constant ERR-DISPUTE-NOT-FOUND (err u405))
(define-constant ERR-ALREADY-VOTED (err u406))
(define-constant ERR-VOTING-CLOSED (err u407))
(define-constant ERR-INVALID-VOTE (err u408))
(define-constant ERR-INSUFFICIENT-STAKE (err u409))
(define-constant ERR-ALREADY-ARBITRATOR (err u410))
(define-constant ERR-DISPUTE-RESOLVED (err u411))

;; Arbitrator Status Constants
(define-constant STATUS-ACTIVE u1)
(define-constant STATUS-SUSPENDED u2)
(define-constant STATUS-REMOVED u3)

;; Dispute Status Constants
(define-constant DISPUTE-OPEN u1)
(define-constant DISPUTE-VOTING u2)
(define-constant DISPUTE-RESOLVED u3)
(define-constant DISPUTE-CANCELLED u4)

;; Vote Options
(define-constant VOTE-BUYER u1)
(define-constant VOTE-SELLER u2)
(define-constant VOTE-SPLIT u3)

;; Data Variables
(define-data-var next-dispute-id uint u1)
(define-data-var min-arbitrator-stake uint u10000)
(define-data-var voting-duration uint u1440) ;; ~10 days in blocks
(define-data-var min-arbitrators-for-dispute uint u3)
(define-data-var arbitration-fee uint u50) ;; 0.5% of escrow amount

;; Arbitrator Data
(define-map arbitrators
  { arbitrator: principal }
  {
    stake-amount: uint,
    status: uint,
    cases-handled: uint,
    accuracy-rate: uint,
    registration-date: uint,
    reputation-score: uint,
    specialization: (string-ascii 64)
  }
)

;; Dispute Management
(define-map disputes
  { dispute-id: uint }
  {
    escrow-id: uint,
    plaintiff: principal,
    defendant: principal,
    arbitrator-pool: (list 5 principal),
    status: uint,
    created-at: uint,
    voting-deadline: uint,
    description: (string-ascii 512),
    evidence-hash: (string-ascii 64),
    total-votes: uint,
    buyer-votes: uint,
    seller-votes: uint,
    split-votes: uint,
    resolution: (optional uint)
  }
)

;; Arbitrator Votes
(define-map dispute-votes
  { dispute-id: uint, arbitrator: principal }
  {
    vote: uint,
    voted-at: uint,
    reasoning: (string-ascii 256),
    weight: uint
  }
)

;; Arbitrator Assignment
(define-map arbitrator-assignments
  { dispute-id: uint, arbitrator: principal }
  {
    assigned-at: uint,
    is-active: bool,
    response-deadline: uint
  }
)

;; Arbitrator Performance Tracking
(define-map arbitrator-performance
  { arbitrator: principal, period: uint }
  {
    disputes-assigned: uint,
    disputes-completed: uint,
    accuracy-score: uint,
    response-time-avg: uint,
    fees-earned: uint
  }
)

;; Governance Proposals
(define-map governance-proposals
  { proposal-id: uint }
  {
    proposer: principal,
    title: (string-ascii 128),
    description: (string-ascii 512),
    proposal-type: uint,
    parameter-change: (optional { parameter: (string-ascii 32), new-value: uint }),
    votes-for: uint,
    votes-against: uint,
    voting-deadline: uint,
    status: uint,
    execution-date: (optional uint)
  }
)

;; Public Functions

;; Register as arbitrator (requires staking)
(define-public (register-arbitrator (stake-amount uint) (specialization (string-ascii 64)))
  (let (
    (arbitrator tx-sender)
  )
    (asserts! (>= stake-amount (var-get min-arbitrator-stake)) ERR-INSUFFICIENT-STAKE)
    (asserts! (is-none (map-get? arbitrators { arbitrator: arbitrator })) ERR-ALREADY-ARBITRATOR)
    
    (map-set arbitrators
      { arbitrator: arbitrator }
      {
        stake-amount: stake-amount,
        status: STATUS-ACTIVE,
        cases-handled: u0,
        accuracy-rate: u100, ;; Start with 100% accuracy
        registration-date: burn-block-height,
        reputation-score: u100,
        specialization: specialization
      }
    )
    
    (ok true)
  )
)

;; Create dispute for escrow
(define-public (create-dispute 
  (escrow-id uint) 
  (defendant principal) 
  (description (string-ascii 512)) 
  (evidence-hash (string-ascii 64))
)
  (let (
    (dispute-id (var-get next-dispute-id))
    (plaintiff tx-sender)
    (arbitrator-pool (list tx-sender)) ;; Simplified: use caller as arbitrator
    (voting-deadline (+ burn-block-height (var-get voting-duration)))
  )
    ;; Simplified check for demonstration
    (asserts! (> (len arbitrator-pool) u0) ERR-ARBITRATOR-NOT-FOUND)
    
    (map-set disputes
      { dispute-id: dispute-id }
      {
        escrow-id: escrow-id,
        plaintiff: plaintiff,
        defendant: defendant,
        arbitrator-pool: arbitrator-pool,
        status: DISPUTE-OPEN,
        created-at: burn-block-height,
        voting-deadline: voting-deadline,
        description: description,
        evidence-hash: evidence-hash,
        total-votes: u0,
        buyer-votes: u0,
        seller-votes: u0,
        split-votes: u0,
        resolution: none
      }
    )
    
    ;; Assign arbitrators to dispute
    (unwrap-panic (assign-arbitrators-to-dispute dispute-id arbitrator-pool))
    
    (var-set next-dispute-id (+ dispute-id u1))
    (ok dispute-id)
  )
)

;; Submit vote on dispute (arbitrators only)
(define-public (vote-on-dispute 
  (dispute-id uint) 
  (vote uint) 
  (reasoning (string-ascii 256))
)
  (let (
    (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) ERR-DISPUTE-NOT-FOUND))
    (arbitrator tx-sender)
    (arbitrator-info (unwrap! (map-get? arbitrators { arbitrator: arbitrator }) ERR-ARBITRATOR-NOT-FOUND))
  )
    (asserts! (is-eq (get status arbitrator-info) STATUS-ACTIVE) ERR-NOT-AUTHORIZED)
    (asserts! (is-some (index-of (get arbitrator-pool dispute) arbitrator)) ERR-NOT-AUTHORIZED)
    (asserts! (< burn-block-height (get voting-deadline dispute)) ERR-VOTING-CLOSED)
    (asserts! (is-none (map-get? dispute-votes { dispute-id: dispute-id, arbitrator: arbitrator })) ERR-ALREADY-VOTED)
    (asserts! (or (is-eq vote VOTE-BUYER) (or (is-eq vote VOTE-SELLER) (is-eq vote VOTE-SPLIT))) ERR-INVALID-VOTE)
    
    ;; Calculate vote weight based on reputation
    (let ((vote-weight (if (>= (get reputation-score arbitrator-info) u10) (/ (get reputation-score arbitrator-info) u10) u1)))
      ;; Record vote
      (map-set dispute-votes
        { dispute-id: dispute-id, arbitrator: arbitrator }
        {
          vote: vote,
          voted-at: burn-block-height,
          reasoning: reasoning,
          weight: vote-weight
        }
      )
      
      ;; Update dispute vote counts
      (let (
        (new-total-votes (+ (get total-votes dispute) vote-weight))
        (new-buyer-votes (+ (get buyer-votes dispute) (if (is-eq vote VOTE-BUYER) vote-weight u0)))
        (new-seller-votes (+ (get seller-votes dispute) (if (is-eq vote VOTE-SELLER) vote-weight u0)))
        (new-split-votes (+ (get split-votes dispute) (if (is-eq vote VOTE-SPLIT) vote-weight u0)))
      )
        (map-set disputes
          { dispute-id: dispute-id }
          (merge dispute {
            total-votes: new-total-votes,
            buyer-votes: new-buyer-votes,
            seller-votes: new-seller-votes,
            split-votes: new-split-votes
          })
        )
        
        ;; Check if voting should be closed
        (unwrap-panic (maybe-close-voting dispute-id))
        
        (ok true)
      )
    )
  )
)

;; Finalize dispute resolution
(define-public (finalize-dispute (dispute-id uint))
  (let (
    (dispute (unwrap! (map-get? disputes { dispute-id: dispute-id }) ERR-DISPUTE-NOT-FOUND))
    (caller tx-sender)
  )
    (asserts! (>= burn-block-height (get voting-deadline dispute)) ERR-VOTING-CLOSED)
    (asserts! (is-eq (get status dispute) DISPUTE-VOTING) ERR-DISPUTE-RESOLVED)
    
    ;; Determine winner
    (let (
      (buyer-votes (get buyer-votes dispute))
      (seller-votes (get seller-votes dispute))
      (split-votes (get split-votes dispute))
      (resolution (get-dispute-resolution buyer-votes seller-votes split-votes))
    )
      (map-set disputes
        { dispute-id: dispute-id }
        (merge dispute {
          status: DISPUTE-RESOLVED,
          resolution: (some resolution)
        })
      )
      
      ;; Update arbitrator performance
      (unwrap-panic (update-arbitrator-performance dispute-id resolution))
      
      (ok resolution)
    )
  )
)

;; Update arbitrator reputation based on dispute outcome
(define-public (update-reputation (arbitrator principal) (dispute-id uint) (correct-vote bool))
  (let (
    (arbitrator-info (unwrap! (map-get? arbitrators { arbitrator: arbitrator }) ERR-ARBITRATOR-NOT-FOUND))
    (current-reputation (get reputation-score arbitrator-info))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    
    (let (
      (reputation-change (if correct-vote u5 (- u0 u3)))
      (temp-reputation (+ current-reputation reputation-change))
      (clamped-high (if (> temp-reputation u200) u200 temp-reputation))
      (new-reputation (if (< clamped-high u10) u10 clamped-high))
    )
      (map-set arbitrators
        { arbitrator: arbitrator }
        (merge arbitrator-info {
          reputation-score: new-reputation,
          cases-handled: (+ (get cases-handled arbitrator-info) u1)
        })
      )
      
      (ok new-reputation)
    )
  )
)

;; Suspend arbitrator (governance function)
(define-public (suspend-arbitrator (arbitrator principal))
  (let (
    (arbitrator-info (unwrap! (map-get? arbitrators { arbitrator: arbitrator }) ERR-ARBITRATOR-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    
    (map-set arbitrators
      { arbitrator: arbitrator }
      (merge arbitrator-info { status: STATUS-SUSPENDED })
    )
    
    (ok true)
  )
)

;; Read-Only Functions

(define-read-only (get-arbitrator (arbitrator principal))
  (map-get? arbitrators { arbitrator: arbitrator })
)

(define-read-only (get-dispute (dispute-id uint))
  (map-get? disputes { dispute-id: dispute-id })
)

(define-read-only (get-dispute-vote (dispute-id uint) (arbitrator principal))
  (map-get? dispute-votes { dispute-id: dispute-id, arbitrator: arbitrator })
)

(define-read-only (get-arbitrator-assignment (dispute-id uint) (arbitrator principal))
  (map-get? arbitrator-assignments { dispute-id: dispute-id, arbitrator: arbitrator })
)

(define-read-only (get-next-dispute-id)
  (var-get next-dispute-id)
)

(define-read-only (get-governance-params)
  {
    min-arbitrator-stake: (var-get min-arbitrator-stake),
    voting-duration: (var-get voting-duration),
    min-arbitrators-for-dispute: (var-get min-arbitrators-for-dispute),
    arbitration-fee: (var-get arbitration-fee)
  }
)

;; Private Functions

(define-private (get-available-arbitrators)
  ;; Simplified: returns empty list for now
  ;; In full implementation, would query active arbitrators
  (list)
)

(define-private (assign-arbitrators-to-dispute (dispute-id uint) (arbitrator-list (list 5 principal)))
  ;; Simplified assignment logic
  (ok true)
)

(define-private (maybe-close-voting (dispute-id uint))
  ;; Check if enough votes received or deadline passed
  (ok true)
)

(define-private (get-dispute-resolution (buyer-votes uint) (seller-votes uint) (split-votes uint))
  (if (> buyer-votes seller-votes)
    (if (> buyer-votes split-votes) VOTE-BUYER VOTE-SPLIT)
    (if (> seller-votes split-votes) VOTE-SELLER VOTE-SPLIT)
  )
)

(define-private (update-arbitrator-performance (dispute-id uint) (resolution uint))
  ;; Update performance metrics for all participating arbitrators
  (ok true)
)

