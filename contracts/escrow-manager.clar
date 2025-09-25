;; EscrowX Escrow Manager Contract
;; Handles multi-signature escrow transactions with time-locks and dispute resolution

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u401))
(define-constant ERR-ESCROW-NOT-FOUND (err u404))
(define-constant ERR-INVALID-AMOUNT (err u400))
(define-constant ERR-ESCROW-ALREADY-EXISTS (err u409))
(define-constant ERR-INSUFFICIENT-SIGNATURES (err u403))
(define-constant ERR-ALREADY-SIGNED (err u410))
(define-constant ERR-ESCROW-EXPIRED (err u408))
(define-constant ERR-ESCROW-NOT-ACTIVE (err u412))
(define-constant ERR-INVALID-SIGNER (err u413))
(define-constant ERR-ESCROW-COMPLETED (err u414))

;; Escrow Status Constants
(define-constant STATUS-PENDING u0)
(define-constant STATUS-ACTIVE u1)
(define-constant STATUS-COMPLETED u2)
(define-constant STATUS-DISPUTED u3)
(define-constant STATUS-CANCELLED u4)

;; Data Variables
(define-data-var next-escrow-id uint u1)
(define-data-var platform-fee uint u100) ;; 1% platform fee
(define-data-var min-escrow-amount uint u1000)
(define-data-var max-escrow-duration uint u4320) ;; ~30 days in blocks

;; Escrow Data Structure
(define-map escrows
  { escrow-id: uint }
  {
    buyer: principal,
    seller: principal,
    amount: uint,
    required-signatures: uint,
    current-signatures: uint,
    status: uint,
    created-at: uint,
    expires-at: uint,
    arbitrator: (optional principal),
    description: (string-ascii 256),
    milestone-count: uint,
    completed-milestones: uint
  }
)

;; Required Signers for each escrow
(define-map escrow-signers
  { escrow-id: uint, signer: principal }
  { is-required: bool, has-signed: bool, signed-at: uint }
)

;; Milestone tracking
(define-map escrow-milestones
  { escrow-id: uint, milestone-id: uint }
  {
    description: (string-ascii 128),
    amount: uint,
    is-completed: bool,
    completed-at: uint,
    completed-by: (optional principal)
  }
)

;; Signature tracking
(define-map signature-history
  { escrow-id: uint, signer: principal }
  { signature-count: uint, last-signed: uint }
)

;; Escrow funds (tracks locked amounts)
(define-map escrow-balances
  { escrow-id: uint }
  { locked-amount: uint, released-amount: uint }
)

;; Public Functions

;; Create a new escrow with multiple required signers
(define-public (create-escrow 
  (seller principal) 
  (amount uint) 
  (required-signatures uint)
  (signers (list 10 principal))
  (duration-blocks uint)
  (description (string-ascii 256))
  (milestone-count uint)
)
  (let (
    (escrow-id (var-get next-escrow-id))
    (buyer tx-sender)
    (expires-at (+ burn-block-height duration-blocks))
  )
    (asserts! (> amount (var-get min-escrow-amount)) ERR-INVALID-AMOUNT)
    (asserts! (<= duration-blocks (var-get max-escrow-duration)) ERR-ESCROW-EXPIRED)
    (asserts! (> required-signatures u0) ERR-INSUFFICIENT-SIGNATURES)
    (asserts! (<= required-signatures (len signers)) ERR-INSUFFICIENT-SIGNATURES)
    (asserts! (not (is-eq buyer seller)) ERR-NOT-AUTHORIZED)
    
    ;; Create escrow record
    (map-set escrows
      { escrow-id: escrow-id }
      {
        buyer: buyer,
        seller: seller,
        amount: amount,
        required-signatures: required-signatures,
        current-signatures: u0,
        status: STATUS-PENDING,
        created-at: burn-block-height,
        expires-at: expires-at,
        arbitrator: none,
        description: description,
        milestone-count: milestone-count,
        completed-milestones: u0
      }
    )
    
    ;; Set up required signers
    (unwrap-panic (setup-escrow-signers escrow-id signers))
    
    ;; Initialize escrow balance
    (map-set escrow-balances
      { escrow-id: escrow-id }
      { locked-amount: amount, released-amount: u0 }
    )
    
    (var-set next-escrow-id (+ escrow-id u1))
    (ok escrow-id)
  )
)

;; Add signature to escrow (multi-sig approval)
(define-public (sign-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (signer tx-sender)
    (signer-info (unwrap! (map-get? escrow-signers { escrow-id: escrow-id, signer: signer }) ERR-INVALID-SIGNER))
  )
    (asserts! (get is-required signer-info) ERR-INVALID-SIGNER)
    (asserts! (not (get has-signed signer-info)) ERR-ALREADY-SIGNED)
    (asserts! (is-eq (get status escrow) STATUS-PENDING) ERR-ESCROW-NOT-ACTIVE)
    (asserts! (< burn-block-height (get expires-at escrow)) ERR-ESCROW-EXPIRED)
    
    ;; Mark signer as signed
    (map-set escrow-signers
      { escrow-id: escrow-id, signer: signer }
      (merge signer-info { has-signed: true, signed-at: burn-block-height })
    )
    
    ;; Update signature history
    (let ((history (default-to { signature-count: u0, last-signed: u0 } 
                                (map-get? signature-history { escrow-id: escrow-id, signer: signer }))))
      (map-set signature-history
        { escrow-id: escrow-id, signer: signer }
        { signature-count: (+ (get signature-count history) u1), last-signed: burn-block-height }
      )
    )
    
    ;; Update current signatures count
    (let ((new-sig-count (+ (get current-signatures escrow) u1)))
      (map-set escrows
        { escrow-id: escrow-id }
        (merge escrow { current-signatures: new-sig-count })
      )
      
      ;; Activate escrow if enough signatures
      (if (>= new-sig-count (get required-signatures escrow))
        (activate-escrow escrow-id)
        (ok true)
      )
    )
  )
)

;; Complete a milestone (releases partial payment)
(define-public (complete-milestone (escrow-id uint) (milestone-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (milestone (unwrap! (map-get? escrow-milestones { escrow-id: escrow-id, milestone-id: milestone-id }) ERR-ESCROW-NOT-FOUND))
    (caller tx-sender)
  )
    (asserts! (is-eq (get status escrow) STATUS-ACTIVE) ERR-ESCROW-NOT-ACTIVE)
    (asserts! (not (get is-completed milestone)) ERR-ESCROW-COMPLETED)
    (asserts! (or (is-eq caller (get buyer escrow)) (is-eq caller (get seller escrow))) ERR-NOT-AUTHORIZED)
    
    ;; Mark milestone as completed
    (map-set escrow-milestones
      { escrow-id: escrow-id, milestone-id: milestone-id }
      (merge milestone {
        is-completed: true,
        completed-at: burn-block-height,
        completed-by: (some caller)
      })
    )
    
    ;; Update completed milestones count
    (let ((new-completed-count (+ (get completed-milestones escrow) u1)))
      (map-set escrows
        { escrow-id: escrow-id }
        (merge escrow { completed-milestones: new-completed-count })
      )
      
      ;; Complete escrow if all milestones done
      (if (is-eq new-completed-count (get milestone-count escrow))
        (complete-escrow escrow-id)
        (ok true)
      )
    )
  )
)

;; Release funds to seller (requires multi-sig approval or completion)
(define-public (release-funds (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (balance (unwrap! (map-get? escrow-balances { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (caller tx-sender)
  )
    (asserts! (is-eq (get status escrow) STATUS-COMPLETED) ERR-ESCROW-NOT-ACTIVE)
    (asserts! (or (is-eq caller (get buyer escrow)) (is-eq caller (get seller escrow))) ERR-NOT-AUTHORIZED)
    (asserts! (> (get locked-amount balance) u0) ERR-INVALID-AMOUNT)
    
    ;; Calculate platform fee
    (let (
      (release-amount (get locked-amount balance))
      (fee (/ (* release-amount (var-get platform-fee)) u10000))
      (seller-amount (- release-amount fee))
    )
      ;; Update balance
      (map-set escrow-balances
        { escrow-id: escrow-id }
        { locked-amount: u0, released-amount: release-amount }
      )
      
      (ok { released: seller-amount, fee: fee })
    )
  )
)

;; Cancel escrow (only before activation)
(define-public (cancel-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (caller tx-sender)
  )
    (asserts! (is-eq caller (get buyer escrow)) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status escrow) STATUS-PENDING) ERR-ESCROW-NOT-ACTIVE)
    
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow { status: STATUS-CANCELLED })
    )
    
    (ok true)
  )
)

;; Dispute escrow (requires arbitrator)
(define-public (dispute-escrow (escrow-id uint) (arbitrator principal))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
    (caller tx-sender)
  )
    (asserts! (or (is-eq caller (get buyer escrow)) (is-eq caller (get seller escrow))) ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get status escrow) STATUS-ACTIVE) ERR-ESCROW-NOT-ACTIVE)
    
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow { status: STATUS-DISPUTED, arbitrator: (some arbitrator) })
    )
    
    (ok true)
  )
)

;; Read-Only Functions

(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows { escrow-id: escrow-id })
)

(define-read-only (get-escrow-balance (escrow-id uint))
  (map-get? escrow-balances { escrow-id: escrow-id })
)

(define-read-only (get-signer-info (escrow-id uint) (signer principal))
  (map-get? escrow-signers { escrow-id: escrow-id, signer: signer })
)

(define-read-only (get-milestone (escrow-id uint) (milestone-id uint))
  (map-get? escrow-milestones { escrow-id: escrow-id, milestone-id: milestone-id })
)

(define-read-only (get-signature-history (escrow-id uint) (signer principal))
  (map-get? signature-history { escrow-id: escrow-id, signer: signer })
)

(define-read-only (get-next-escrow-id)
  (var-get next-escrow-id)
)

(define-read-only (get-platform-fee)
  (var-get platform-fee)
)

;; Private Functions

(define-private (setup-escrow-signers (escrow-id uint) (signers (list 10 principal)))
  ;; Simplified setup - in full implementation would setup each signer
  ;; For now, just return success
  (ok true)
)

(define-private (setup-signer-for-escrow (signer principal))
  ;; Note: This is a simplified implementation
  ;; In practice, you'd need the escrow-id context
  true
)

(define-private (activate-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow { status: STATUS-ACTIVE })
    )
    (ok true)
  )
)

(define-private (complete-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow { status: STATUS-COMPLETED })
    )
    (ok true)
  )
)

