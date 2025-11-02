;; title: remittance-router
;; version: 1.0.0
;; summary: Low-cost international money transfer system with instant settlements
;; description: Convert currencies, route transfers optimally, settle transactions instantly, and provide exchange rate guarantees

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-invalid-currency (err u104))
(define-constant err-rate-expired (err u105))
(define-constant err-slippage-exceeded (err u106))
(define-constant err-transfer-failed (err u107))
(define-constant err-unauthorized (err u108))
(define-constant err-rate-locked (err u109))
(define-constant err-invalid-recipient (err u110))

;; Currency codes as constants
(define-constant currency-usd u1)
(define-constant currency-eur u2)
(define-constant currency-gbp u3)
(define-constant currency-jpy u4)
(define-constant currency-cad u5)
(define-constant currency-aud u6)
(define-constant currency-inr u7)
(define-constant currency-mxn u8)

;; Transfer status constants
(define-constant status-pending u1)
(define-constant status-completed u2)
(define-constant status-failed u3)
(define-constant status-cancelled u4)

;; Fee basis points (0.5% = 50 basis points out of 10000)
(define-constant fee-basis-points u50)
(define-constant basis-points-divisor u10000)

;; Rate validity period (in blocks, ~1 hour = 60 blocks)
(define-constant rate-validity-period u60)

;; Data Variables
(define-data-var transfer-nonce uint u0)
(define-data-var protocol-fee-collected uint u0)

;; Data Maps

;; Exchange rates: from-currency -> to-currency -> rate (scaled by 1000000)
(define-map exchange-rates
  { from-currency: uint, to-currency: uint }
  { rate: uint, last-updated: uint }
)

;; User balances by currency
(define-map balances
  { user: principal, currency: uint }
  { amount: uint }
)

;; Transfer records
(define-map transfers
  uint
  {
    sender: principal,
    recipient: principal,
    from-currency: uint,
    to-currency: uint,
    send-amount: uint,
    receive-amount: uint,
    exchange-rate: uint,
    fee-amount: uint,
    status: uint,
    initiated-at: uint,
    completed-at: (optional uint)
  }
)

;; Locked exchange rates for pending transfers
(define-map rate-locks
  uint
  {
    rate: uint,
    expires-at: uint
  }
)

;; Liquidity pools by currency pair
(define-map liquidity-pools
  { from-currency: uint, to-currency: uint }
  { available: uint }
)

;; Private Functions

(define-private (calculate-fee (amount uint))
  (/ (* amount fee-basis-points) basis-points-divisor)
)

(define-private (calculate-receive-amount (send-amount uint) (rate uint))
  (/ (* send-amount rate) u1000000)
)

(define-private (is-rate-valid (updated-at uint))
  (<= (- stacks-block-height updated-at) rate-validity-period)
)

(define-private (get-balance-or-default (user principal) (currency uint))
  (default-to u0 (get amount (map-get? balances { user: user, currency: currency })))
)

(define-private (update-balance (user principal) (currency uint) (new-amount uint))
  (map-set balances
    { user: user, currency: currency }
    { amount: new-amount }
  )
)

;; Public Functions

;; Set exchange rate (owner only)
(define-public (set-exchange-rate (from-currency uint) (to-currency uint) (rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (> rate u0) err-invalid-amount)
    (asserts! (and (<= from-currency u8) (<= to-currency u8)) err-invalid-currency)
    (asserts! (not (is-eq from-currency to-currency)) err-invalid-currency)
    
    (ok (map-set exchange-rates
      { from-currency: from-currency, to-currency: to-currency }
      { rate: rate, last-updated: stacks-block-height }
    ))
  )
)

;; Add liquidity to a currency pair pool (owner only)
(define-public (add-liquidity (from-currency uint) (to-currency uint) (amount uint))
  (let
    (
      (current-pool (default-to { available: u0 }
        (map-get? liquidity-pools { from-currency: from-currency, to-currency: to-currency })))
      (new-amount (+ (get available current-pool) amount))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (> amount u0) err-invalid-amount)
    
    (ok (map-set liquidity-pools
      { from-currency: from-currency, to-currency: to-currency }
      { available: new-amount }
    ))
  )
)

;; Deposit funds in a specific currency
(define-public (deposit (currency uint) (amount uint))
  (let
    (
      (current-balance (get-balance-or-default tx-sender currency))
      (new-balance (+ current-balance amount))
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= currency u8) err-invalid-currency)
    
    ;; Transfer STX to contract (representing currency deposit)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update user balance
    (update-balance tx-sender currency new-balance)
    (ok new-balance)
  )
)

;; Withdraw funds in a specific currency
(define-public (withdraw (currency uint) (amount uint))
  (let
    (
      (current-balance (get-balance-or-default tx-sender currency))
      (new-balance (- current-balance amount))
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (<= currency u8) err-invalid-currency)
    (asserts! (>= current-balance amount) err-insufficient-balance)
    
    ;; Transfer STX from contract to user
    (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
    
    ;; Update user balance
    (update-balance tx-sender currency new-balance)
    (ok new-balance)
  )
)

;; Initiate a cross-border transfer with rate lock
(define-public (initiate-transfer
    (recipient principal)
    (from-currency uint)
    (to-currency uint)
    (send-amount uint)
    (min-receive-amount uint)
  )
  (let
    (
      (transfer-id (+ (var-get transfer-nonce) u1))
      (rate-data (unwrap! (map-get? exchange-rates
        { from-currency: from-currency, to-currency: to-currency }) err-not-found))
      (rate (get rate rate-data))
      (last-updated (get last-updated rate-data))
      (fee (calculate-fee send-amount))
      (amount-after-fee (- send-amount fee))
      (receive-amount (calculate-receive-amount amount-after-fee rate))
      (sender-balance (get-balance-or-default tx-sender from-currency))
    )
    ;; Validations
    (asserts! (not (is-eq tx-sender recipient)) err-invalid-recipient)
    (asserts! (> send-amount u0) err-invalid-amount)
    (asserts! (not (is-eq from-currency to-currency)) err-invalid-currency)
    (asserts! (is-rate-valid last-updated) err-rate-expired)
    (asserts! (>= receive-amount min-receive-amount) err-slippage-exceeded)
    (asserts! (>= sender-balance send-amount) err-insufficient-balance)
    
    ;; Deduct from sender's balance
    (update-balance tx-sender from-currency (- sender-balance send-amount))
    
    ;; Lock the exchange rate
    (map-set rate-locks transfer-id
      {
        rate: rate,
        expires-at: (+ stacks-block-height rate-validity-period)
      }
    )
    
    ;; Record the transfer
    (map-set transfers transfer-id
      {
        sender: tx-sender,
        recipient: recipient,
        from-currency: from-currency,
        to-currency: to-currency,
        send-amount: send-amount,
        receive-amount: receive-amount,
        exchange-rate: rate,
        fee-amount: fee,
        status: status-pending,
        initiated-at: stacks-block-height,
        completed-at: none
      }
    )
    
    ;; Update protocol fees
    (var-set protocol-fee-collected (+ (var-get protocol-fee-collected) fee))
    
    ;; Increment transfer nonce
    (var-set transfer-nonce transfer-id)
    
    (ok transfer-id)
  )
)

;; Complete a transfer (settle to recipient)
(define-public (complete-transfer (transfer-id uint))
  (let
    (
      (transfer-data (unwrap! (map-get? transfers transfer-id) err-not-found))
      (rate-lock (unwrap! (map-get? rate-locks transfer-id) err-not-found))
      (recipient (get recipient transfer-data))
      (to-currency (get to-currency transfer-data))
      (receive-amount (get receive-amount transfer-data))
      (recipient-balance (get-balance-or-default recipient to-currency))
    )
    ;; Validations
    (asserts! (is-eq (get status transfer-data) status-pending) err-transfer-failed)
    (asserts! (<= stacks-block-height (get expires-at rate-lock)) err-rate-expired)
    
    ;; Credit recipient's balance
    (update-balance recipient to-currency (+ recipient-balance receive-amount))
    
    ;; Update transfer status
    (map-set transfers transfer-id
      (merge transfer-data {
        status: status-completed,
        completed-at: (some stacks-block-height)
      })
    )
    
    (ok true)
  )
)

;; Cancel a pending transfer
(define-public (cancel-transfer (transfer-id uint))
  (let
    (
      (transfer-data (unwrap! (map-get? transfers transfer-id) err-not-found))
      (sender (get sender transfer-data))
      (from-currency (get from-currency transfer-data))
      (send-amount (get send-amount transfer-data))
      (sender-balance (get-balance-or-default sender from-currency))
    )
    ;; Validations
    (asserts! (is-eq tx-sender sender) err-unauthorized)
    (asserts! (is-eq (get status transfer-data) status-pending) err-transfer-failed)
    
    ;; Refund sender
    (update-balance sender from-currency (+ sender-balance send-amount))
    
    ;; Update transfer status
    (map-set transfers transfer-id
      (merge transfer-data { status: status-cancelled })
    )
    
    (ok true)
  )
)

;; Execute instant transfer (combines initiate and complete)
(define-public (instant-transfer
    (recipient principal)
    (from-currency uint)
    (to-currency uint)
    (send-amount uint)
    (min-receive-amount uint)
  )
  (let
    (
      (transfer-id-response (try! (initiate-transfer
        recipient from-currency to-currency send-amount min-receive-amount)))
    )
    (try! (complete-transfer transfer-id-response))
    (ok transfer-id-response)
  )
)

;; Read-Only Functions

(define-read-only (get-exchange-rate (from-currency uint) (to-currency uint))
  (map-get? exchange-rates { from-currency: from-currency, to-currency: to-currency })
)

(define-read-only (get-balance (user principal) (currency uint))
  (ok (get-balance-or-default user currency))
)

(define-read-only (get-transfer (transfer-id uint))
  (map-get? transfers transfer-id)
)

(define-read-only (get-rate-lock (transfer-id uint))
  (map-get? rate-locks transfer-id)
)

(define-read-only (get-liquidity-pool (from-currency uint) (to-currency uint))
  (map-get? liquidity-pools { from-currency: from-currency, to-currency: to-currency })
)

(define-read-only (calculate-transfer-details (send-amount uint) (from-currency uint) (to-currency uint))
  (match (map-get? exchange-rates { from-currency: from-currency, to-currency: to-currency })
    rate-data
      (let
        (
          (rate (get rate rate-data))
          (fee (calculate-fee send-amount))
          (amount-after-fee (- send-amount fee))
          (receive-amount (calculate-receive-amount amount-after-fee rate))
        )
        (ok {
          send-amount: send-amount,
          fee-amount: fee,
          receive-amount: receive-amount,
          exchange-rate: rate,
          rate-valid: (is-rate-valid (get last-updated rate-data))
        })
      )
    err-not-found
  )
)

(define-read-only (get-total-transfers)
  (var-get transfer-nonce)
)

(define-read-only (get-protocol-fees)
  (var-get protocol-fee-collected)
)

