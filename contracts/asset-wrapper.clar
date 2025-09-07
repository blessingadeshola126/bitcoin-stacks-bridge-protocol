;; Bitcoin-Stacks Bridge Protocol - Asset Wrapper Contract
;; Manages the wrapping and unwrapping of Bitcoin assets on Stacks

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED u300)
(define-constant ERR_INVALID_AMOUNT u301)
(define-constant ERR_INSUFFICIENT_BALANCE u302)
(define-constant ERR_INVALID_PROOF u303)
(define-constant ERR_ALREADY_WRAPPED u304)
(define-constant ERR_INVALID_UNWRAP u305)
(define-constant ERR_INSUFFICIENT_COLLATERAL u306)
(define-constant ERR_BRIDGE_PAUSED u307)
(define-constant ERR_INVALID_FEE u308)
(define-constant ERR_WRAPPER_NOT_FOUND u309)

(define-constant MIN_WRAP_AMOUNT u10000) ;; 0.0001 BTC minimum
(define-constant MAX_WRAP_AMOUNT u1000000000) ;; 10 BTC maximum
(define-constant COLLATERAL_RATIO u15000) ;; 150% collateralization (in basis points)
(define-constant BASE_FEE u100) ;; 1% base fee (in basis points)

;; Data Variables
(define-data-var contract-admin principal CONTRACT_OWNER)
(define-data-var bridge-active bool true)
(define-data-var total-wrapped uint u0)
(define-data-var total-unwrapped uint u0)
(define-data-var bridge-fee uint BASE_FEE)
(define-data-var emergency-pause-height (optional uint) none)

;; Wrapped Bitcoin token
(define-fungible-token wrapped-bitcoin)

;; Data Maps
(define-map wrap-requests
  { request-id: (string-ascii 32) }
  {
    requester: principal,
    amount: uint,
    btc-txid: (buff 32),
    submit-height: uint,
    status: (string-ascii 16),
    fee-paid: uint,
    collateral-locked: uint,
    expiry-height: uint
  }
)

(define-map unwrap-requests
  { request-id: (string-ascii 32) }
  {
    requester: principal,
    amount: uint,
    btc-address: (string-ascii 64),
    request-height: uint,
    status: (string-ascii 16),
    fee-paid: uint,
    processing-height: (optional uint)
  }
)

(define-map bridge-operators
  principal
  {
    is-active: bool,
    collateral-amount: uint,
    total-wrapped: uint,
    total-unwrapped: uint,
    reputation-score: uint,
    last-activity: uint
  }
)

(define-map user-balances
  principal
  {
    wrapped-balance: uint,
    total-wrapped: uint,
    total-unwrapped: uint
  }
)

(define-map bitcoin-proofs
  { proof-hash: (buff 32) }
  {
    txid: (buff 32),
    is-valid: bool,
    verification-height: uint
  }
)

;; Authorization Functions
(define-private (is-contract-admin (user principal))
  (is-eq user (var-get contract-admin))
)

(define-private (is-active-operator (operator principal))
  (match (map-get? bridge-operators operator)
    operator-data (get is-active operator-data)
    false
  )
)

(define-private (is-bridge-active)
  (and (var-get bridge-active)
       (is-none (var-get emergency-pause-height)))
)

;; Administrative Functions
(define-public (set-contract-admin (new-admin principal))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set contract-admin new-admin)
    (ok true)
  )
)

(define-public (toggle-bridge-status)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set bridge-active (not (var-get bridge-active)))
    (ok (var-get bridge-active))
  )
)

(define-public (emergency-pause)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set emergency-pause-height (some block-height))
    (ok true)
  )
)

(define-public (emergency-unpause)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set emergency-pause-height none)
    (ok true)
  )
)

(define-public (update-bridge-fee (new-fee uint))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (<= new-fee u1000) (err ERR_INVALID_FEE)) ;; Max 10% fee
    (var-set bridge-fee new-fee)
    (ok true)
  )
)

;; Bridge Operator Management
(define-public (register-bridge-operator (collateral-amount uint))
  (begin
    (asserts! (is-bridge-active) (err ERR_BRIDGE_PAUSED))
    (asserts! (>= collateral-amount u1000000) (err ERR_INSUFFICIENT_COLLATERAL)) ;; Min 1 STX
    (asserts! (is-none (map-get? bridge-operators tx-sender)) (err ERR_ALREADY_WRAPPED))
    
    ;; Transfer collateral to contract
    ;; (unwrap! (stx-transfer? collateral-amount tx-sender (as-contract tx-sender)) (err ERR_INSUFFICIENT_BALANCE))
    
    (map-set bridge-operators tx-sender
      {
        is-active: true,
        collateral-amount: collateral-amount,
        total-wrapped: u0,
        total-unwrapped: u0,
        reputation-score: u100,
        last-activity: block-height
      }
    )
    
    (map-set collateral-pools { operator: tx-sender }
      {
        total-collateral: collateral-amount,
        locked-collateral: u0,
        available-collateral: collateral-amount,
        last-update: block-height
      }
    )
    
    (ok true)
  )
)

(define-public (deactivate-operator)
  (let (
    (operator-data (unwrap! (map-get? bridge-operators tx-sender) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (asserts! (get is-active operator-data) (err ERR_WRAPPER_NOT_FOUND))
    
    (map-set bridge-operators tx-sender
      (merge operator-data { is-active: false })
    )
    
    ;; Return collateral (in production, would implement withdrawal delay)
    ;; (unwrap! (as-contract (stx-transfer? (get collateral-amount operator-data) tx-sender tx-sender)) (err u1))
    
    (ok true)
  )
)

;; Bitcoin Asset Wrapping
(define-public (request-wrap
  (request-id (string-ascii 32))
  (amount uint)
  (btc-txid (buff 32))
  (proof (buff 1024))
)
  (begin
    (asserts! (is-bridge-active) (err ERR_BRIDGE_PAUSED))
    (asserts! (and (>= amount MIN_WRAP_AMOUNT) (<= amount MAX_WRAP_AMOUNT)) (err ERR_INVALID_AMOUNT))
    (asserts! (is-none (map-get? wrap-requests { request-id: request-id })) (err ERR_ALREADY_WRAPPED))
    
    (let (
      (fee-amount (calculate-fee amount))
      (required-collateral (calculate-collateral amount))
    )
      ;; Verify Bitcoin transaction proof (simplified)
      (asserts! (verify-bitcoin-proof btc-txid proof) (err ERR_INVALID_PROOF))
      
      (map-set wrap-requests { request-id: request-id }
        {
          requester: tx-sender,
          amount: amount,
          btc-txid: btc-txid,
          block-height-stored: block-height,
          status: "pending",
          fee-paid: fee-amount,
          collateral-locked: required-collateral,
          expiry-height: (+ block-height u144) ;; 24 hours expiry
        }
      )
      
      (ok true)
    )
  )
)

(define-public (complete-wrap (request-id (string-ascii 32)))
  (let (
    (wrap-data (unwrap! (map-get? wrap-requests { request-id: request-id }) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (asserts! (is-active-operator tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (is-eq (get status wrap-data) "pending") (err ERR_INVALID_UNWRAP))
    (asserts! (<= block-height (get expiry-height wrap-data)) (err ERR_INVALID_UNWRAP))
    
    ;; Lock collateral
    (try! (lock-operator-collateral tx-sender (get collateral-locked wrap-data)))
    
    ;; Mint wrapped tokens
    (try! (ft-mint? wrapped-bitcoin (get amount wrap-data) (get requester wrap-data)))
    
    ;; Update wrap request status
    (map-set wrap-requests { request-id: request-id }
      (merge wrap-data { status: "completed" })
    )
    
    ;; Update statistics
    (var-set total-wrapped (+ (var-get total-wrapped) (get amount wrap-data)))
    (unwrap-panic (update-user-balance (get requester wrap-data) (get amount wrap-data) true))
    (unwrap-panic (update-operator-stats tx-sender (get amount wrap-data) true))
    
    (ok true)
  )
)

;; Bitcoin Asset Unwrapping
(define-public (request-unwrap
  (request-id (string-ascii 32))
  (amount uint)
  (btc-address (string-ascii 64))
)
  (begin
    (asserts! (is-bridge-active) (err ERR_BRIDGE_PAUSED))
    (asserts! (>= amount MIN_WRAP_AMOUNT) (err ERR_INVALID_AMOUNT))
    (asserts! (is-none (map-get? unwrap-requests { request-id: request-id })) (err ERR_ALREADY_WRAPPED))
    
    ;; Check user has sufficient wrapped tokens
    (asserts! (>= (ft-get-balance wrapped-bitcoin tx-sender) amount) (err ERR_INSUFFICIENT_BALANCE))
    
    (let (
      (fee-amount (calculate-fee amount))
    )
      ;; Burn wrapped tokens
      (try! (ft-burn? wrapped-bitcoin amount tx-sender))
      
      (map-set unwrap-requests { request-id: request-id }
        {
          requester: tx-sender,
          amount: amount,
          btc-address: btc-address,
          request-height: block-height,
          status: "pending",
          fee-paid: fee-amount,
          processing-height: none
        }
      )
      
      (ok true)
    )
  )
)

(define-public (complete-unwrap (request-id (string-ascii 32)) (btc-txid (buff 32)))
  (let (
    (unwrap-data (unwrap! (map-get? unwrap-requests { request-id: request-id }) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (asserts! (is-active-operator tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (is-eq (get status unwrap-data) "pending") (err ERR_INVALID_UNWRAP))
    
    ;; Update unwrap request status
    (map-set unwrap-requests { request-id: request-id }
      (merge unwrap-data {
        status: "completed",
        processing-height: (some block-height)
      })
    )
    
    ;; Release collateral
    (try! (release-operator-collateral tx-sender (calculate-collateral (get amount unwrap-data))))
    
    ;; Update statistics
    (var-set total-unwrapped (+ (var-get total-unwrapped) (get amount unwrap-data)))
    (unwrap-panic (update-user-balance (get requester unwrap-data) (get amount unwrap-data) false))
    (unwrap-panic (update-operator-stats tx-sender (get amount unwrap-data) false))
    
    (ok true)
  )
)

;; Helper Functions
(define-private (calculate-fee (amount uint))
  (/ (* amount (var-get bridge-fee)) u10000)
)

(define-private (calculate-collateral (amount uint))
  (/ (* amount COLLATERAL_RATIO) u10000)
)

(define-private (verify-bitcoin-proof (txid (buff 32)) (proof (buff 1024)))
  ;; Simplified proof verification - in production would implement full SPV
  (> (len proof) u32)
)

(define-private (lock-operator-collateral (operator principal) (amount uint))
  (let (
    (pool-data (unwrap! (map-get? collateral-pools { operator: operator }) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (asserts! (>= (get available-collateral pool-data) amount) (err ERR_INSUFFICIENT_COLLATERAL))
    
    (map-set collateral-pools { operator: operator }
      (merge pool-data {
        locked-collateral: (+ (get locked-collateral pool-data) amount),
        available-collateral: (- (get available-collateral pool-data) amount),
        last-update: block-height
      })
    )
    (ok true)
  )
)

(define-private (release-operator-collateral (operator principal) (amount uint))
  (let (
    (pool-data (unwrap! (map-get? collateral-pools { operator: operator }) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (asserts! (>= (get locked-collateral pool-data) amount) (err ERR_INSUFFICIENT_COLLATERAL))
    
    (map-set collateral-pools { operator: operator }
      (merge pool-data {
        locked-collateral: (- (get locked-collateral pool-data) amount),
        available-collateral: (+ (get available-collateral pool-data) amount),
        last-update: block-height
      })
    )
    (ok true)
  )
)

(define-private (update-user-balance (user principal) (amount uint) (is-wrap bool))
  (let (
    (current-balance (default-to
      { wrapped-balance: u0, pending-wraps: u0, pending-unwraps: u0, total-wrapped: u0, total-unwrapped: u0 }
      (map-get? user-balances user)
    ))
  )
    (begin
      (if is-wrap
        (map-set user-balances user
          (merge current-balance {
            wrapped-balance: (+ (get wrapped-balance current-balance) amount),
            total-wrapped: (+ (get total-wrapped current-balance) amount)
          })
        )
        (map-set user-balances user
          (merge current-balance {
            wrapped-balance: (- (get wrapped-balance current-balance) amount),
            total-unwrapped: (+ (get total-unwrapped current-balance) amount)
          })
        )
      )
      (ok true)
    )
  )
)

(define-private (update-operator-stats (operator principal) (amount uint) (is-wrap bool))
  (let (
    (operator-data (unwrap! (map-get? bridge-operators operator) (err ERR_WRAPPER_NOT_FOUND)))
  )
    (if is-wrap
      (map-set bridge-operators operator
        (merge operator-data {
          total-wrapped: (+ (get total-wrapped operator-data) amount),
          last-activity: block-height
        })
      )
      (map-set bridge-operators operator
        (merge operator-data {
          total-unwrapped: (+ (get total-unwrapped operator-data) amount),
          last-activity: block-height
        })
      )
    )
    (ok true)
  )
)

;; Read Functions
(define-read-only (get-wrap-request (request-id (string-ascii 32)))
  (map-get? wrap-requests { request-id: request-id })
)

(define-read-only (get-unwrap-request (request-id (string-ascii 32)))
  (map-get? unwrap-requests { request-id: request-id })
)

(define-read-only (get-bridge-operator (operator principal))
  (map-get? bridge-operators operator)
)

(define-read-only (get-user-balance (user principal))
  (map-get? user-balances user)
)

(define-read-only (get-collateral-pool (operator principal))
  (map-get? collateral-pools { operator: operator })
)

(define-read-only (get-wrapped-balance (user principal))
  (ft-get-balance wrapped-bitcoin user)
)

(define-read-only (get-total-supply)
  (ft-get-supply wrapped-bitcoin)
)

(define-read-only (get-bridge-active-status)
  (and (var-get bridge-active) (is-none (var-get emergency-pause-height)))
)

(define-read-only (get-bridge-stats)
  {
    total-wrapped: (var-get total-wrapped),
    total-unwrapped: (var-get total-unwrapped),
    total-supply: (ft-get-supply wrapped-bitcoin),
    bridge-fee: (var-get bridge-fee),
    is-active: (is-bridge-active)
  }
)

(define-read-only (get-contract-admin)
  (var-get contract-admin)
)


;; title: asset-wrapper
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

