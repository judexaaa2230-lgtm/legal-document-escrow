;; Legal Document Escrow Manager
;; Smart contract for managing escrow agreements with multi-party signatures

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-already-exists (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-insufficient-funds (err u105))
(define-constant err-already-signed (err u106))
(define-constant err-not-all-signed (err u107))
(define-constant err-escrow-completed (err u108))
(define-constant err-escrow-disputed (err u109))
(define-constant err-deadline-passed (err u110))
(define-constant err-invalid-party (err u111))
(define-constant err-cannot-dispute (err u112))

;; Data Variables
(define-data-var escrow-nonce uint u0)

;; Escrow status enumeration
(define-constant status-pending u1)
(define-constant status-active u2)
(define-constant status-completed u3)
(define-constant status-disputed u4)
(define-constant status-cancelled u5)

;; Data Maps
(define-map escrows
    uint
    {
        initiator: principal,
        beneficiary: principal,
        amount: uint,
        status: uint,
        created-at: uint,
        deadline: uint,
        required-signatures: uint,
        signature-count: uint,
        description: (string-ascii 256),
        dispute-reason: (optional (string-ascii 256))
    }
)

(define-map escrow-signatures
    { escrow-id: uint, signer: principal }
    { signed: bool, signed-at: uint }
)

(define-map escrow-parties
    { escrow-id: uint, party: principal }
    { is-party: bool, role: (string-ascii 50) }
)

(define-map escrow-balances
    uint
    uint
)

;; Read-only functions
(define-read-only (get-escrow (escrow-id uint))
    (map-get? escrows escrow-id)
)

(define-read-only (get-escrow-balance (escrow-id uint))
    (default-to u0 (map-get? escrow-balances escrow-id))
)

(define-read-only (has-signed (escrow-id uint) (signer principal))
    (default-to false 
        (get signed (map-get? escrow-signatures { escrow-id: escrow-id, signer: signer }))
    )
)

(define-read-only (is-party (escrow-id uint) (party principal))
    (default-to false
        (get is-party (map-get? escrow-parties { escrow-id: escrow-id, party: party }))
    )
)

(define-read-only (get-party-role (escrow-id uint) (party principal))
    (get role (map-get? escrow-parties { escrow-id: escrow-id, party: party }))
)

(define-read-only (get-current-nonce)
    (var-get escrow-nonce)
)

;; Private functions
(define-private (increment-nonce)
    (let ((current-nonce (var-get escrow-nonce)))
        (var-set escrow-nonce (+ current-nonce u1))
        current-nonce
    )
)

;; Public functions

;; Create a new escrow agreement
(define-public (create-escrow 
    (beneficiary principal)
    (amount uint)
    (deadline uint)
    (required-signatures uint)
    (description (string-ascii 256))
    (parties (list 10 principal))
)
    (let
        (
            (escrow-id (increment-nonce))
            (current-height stacks-block-height)
        )
        (asserts! (> amount u0) err-invalid-amount)
        (asserts! (> deadline current-height) err-deadline-passed)
        (asserts! (> required-signatures u0) err-invalid-amount)
        
        ;; Create escrow record
        (map-set escrows escrow-id {
            initiator: tx-sender,
            beneficiary: beneficiary,
            amount: amount,
            status: status-pending,
            created-at: current-height,
            deadline: deadline,
            required-signatures: required-signatures,
            signature-count: u0,
            description: description,
            dispute-reason: none
        })
        
        ;; Initialize balance
        (map-set escrow-balances escrow-id u0)
        
        ;; Register initiator and beneficiary as parties
        (map-set escrow-parties 
            { escrow-id: escrow-id, party: tx-sender }
            { is-party: true, role: "initiator" }
        )
        (map-set escrow-parties 
            { escrow-id: escrow-id, party: beneficiary }
            { is-party: true, role: "beneficiary" }
        )
        
        ;; Register additional parties
        (fold register-party-fold parties escrow-id)
        
        (ok escrow-id)
    )
)

;; Helper function to register parties
(define-private (register-party-fold (party principal) (escrow-id uint))
    (begin
        (map-set escrow-parties
            { escrow-id: escrow-id, party: party }
            { is-party: true, role: "signatory" }
        )
        escrow-id
    )
)

;; Deposit funds into escrow
(define-public (deposit-funds (escrow-id uint))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
            (current-balance (get-escrow-balance escrow-id))
        )
        (asserts! (is-eq (get initiator escrow) tx-sender) err-unauthorized)
        (asserts! (is-eq (get status escrow) status-pending) err-escrow-completed)
        
        ;; Transfer funds to contract
        (try! (stx-transfer? (get amount escrow) tx-sender (as-contract tx-sender)))
        
        ;; Update balance and status
        (map-set escrow-balances escrow-id (get amount escrow))
        (map-set escrows escrow-id (merge escrow { status: status-active }))
        
        (ok true)
    )
)

;; Sign the escrow agreement
(define-public (sign-escrow (escrow-id uint))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
            (current-height stacks-block-height)
        )
        (asserts! (is-party escrow-id tx-sender) err-invalid-party)
        (asserts! (is-eq (get status escrow) status-active) err-escrow-completed)
        (asserts! (not (has-signed escrow-id tx-sender)) err-already-signed)
        (asserts! (<= current-height (get deadline escrow)) err-deadline-passed)
        
        ;; Record signature
        (map-set escrow-signatures
            { escrow-id: escrow-id, signer: tx-sender }
            { signed: true, signed-at: current-height }
        )
        
        ;; Update signature count
        (let ((new-count (+ (get signature-count escrow) u1)))
            (map-set escrows escrow-id 
                (merge escrow { signature-count: new-count })
            )
            (ok new-count)
        )
    )
)

;; Release funds to beneficiary (when all signatures collected)
(define-public (release-funds (escrow-id uint))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
            (balance (get-escrow-balance escrow-id))
        )
        (asserts! (is-eq (get status escrow) status-active) err-escrow-completed)
        (asserts! (>= (get signature-count escrow) (get required-signatures escrow)) err-not-all-signed)
        (asserts! (or 
            (is-eq tx-sender (get initiator escrow))
            (is-eq tx-sender (get beneficiary escrow))
        ) err-unauthorized)
        
        ;; Transfer funds to beneficiary
        (try! (as-contract (stx-transfer? balance tx-sender (get beneficiary escrow))))
        
        ;; Update status
        (map-set escrows escrow-id (merge escrow { status: status-completed }))
        (map-set escrow-balances escrow-id u0)
        
        (ok true)
    )
)

;; File a dispute
(define-public (file-dispute (escrow-id uint) (reason (string-ascii 256)))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
        )
        (asserts! (is-party escrow-id tx-sender) err-invalid-party)
        (asserts! (is-eq (get status escrow) status-active) err-cannot-dispute)
        
        ;; Update status to disputed
        (map-set escrows escrow-id 
            (merge escrow { 
                status: status-disputed,
                dispute-reason: (some reason)
            })
        )
        
        (ok true)
    )
)

;; Resolve dispute (contract owner only)
(define-public (resolve-dispute (escrow-id uint) (release-to-beneficiary bool))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
            (balance (get-escrow-balance escrow-id))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (is-eq (get status escrow) status-disputed) err-not-found)
        
        (if release-to-beneficiary
            ;; Release to beneficiary
            (begin
                (try! (as-contract (stx-transfer? balance tx-sender (get beneficiary escrow))))
                (map-set escrows escrow-id (merge escrow { status: status-completed }))
            )
            ;; Refund to initiator
            (begin
                (try! (as-contract (stx-transfer? balance tx-sender (get initiator escrow))))
                (map-set escrows escrow-id (merge escrow { status: status-cancelled }))
            )
        )
        
        (map-set escrow-balances escrow-id u0)
        (ok true)
    )
)

;; Cancel escrow (before funding)
(define-public (cancel-escrow (escrow-id uint))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
        )
        (asserts! (is-eq (get initiator escrow) tx-sender) err-unauthorized)
        (asserts! (is-eq (get status escrow) status-pending) err-escrow-completed)
        
        (map-set escrows escrow-id (merge escrow { status: status-cancelled }))
        (ok true)
    )
)

;; Refund after deadline expires without completion
(define-public (refund-expired (escrow-id uint))
    (let
        (
            (escrow (unwrap! (map-get? escrows escrow-id) err-not-found))
            (balance (get-escrow-balance escrow-id))
            (current-height stacks-block-height)
        )
        (asserts! (is-eq (get status escrow) status-active) err-escrow-completed)
        (asserts! (> current-height (get deadline escrow)) err-cannot-dispute)
        (asserts! (or
            (is-eq tx-sender (get initiator escrow))
            (is-eq tx-sender contract-owner)
        ) err-unauthorized)
        
        ;; Refund to initiator
        (try! (as-contract (stx-transfer? balance tx-sender (get initiator escrow))))
        
        (map-set escrows escrow-id (merge escrow { status: status-cancelled }))
        (map-set escrow-balances escrow-id u0)
        
        (ok true)
    )
)

