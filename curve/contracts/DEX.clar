;; CurveDEX: A decentralized curve-based AMM protocol that distributes rewards to wBTC holders

;; Define SIP-010 fungible token trait
(define-trait token-trait
  (
    (transfer (uint principal principal (optional (buff 34))) (response bool uint))
    (get-balance (principal) (response uint uint))
    (get-name () (response (string-ascii 32) uint))
    (get-symbol () (response (string-ascii 32) uint))
    (get-decimals () (response uint uint))
    (get-total-supply () (response uint uint))
    (get-token-uri () (response (optional (string-utf8 256)) uint))
  )
)

;; Constants
(define-constant PROTOCOL_ADMIN tx-sender)
(define-constant ERR_ADMIN_ONLY (err u100))
(define-constant ERR_BALANCE_TOO_LOW (err u101))
(define-constant ERR_RESERVES_TOO_LOW (err u102))
(define-constant ERR_SLIPPAGE_TOO_HIGH (err u103))
(define-constant ERR_INVALID_INPUT (err u104))
(define-constant ERR_RESERVES_IMBALANCED (err u105))
(define-constant ERR_NO_RESERVES (err u106))
(define-constant ERR_ACCESS_DENIED (err u107))
(define-constant ERR_REWARD_DISTRIBUTION_FAILED (err u108))
(define-constant ERR_CAPACITY_EXCEEDED (err u109))
(define-constant ERR_INVALID_MARKET_ID (err u110))
(define-constant ERR_INVALID_ASSET (err u111))
(define-constant ERR_INVALID_CURVE_PARAM (err u112))
(define-constant ERR_INVALID_ADDRESS (err u113))

;; Fee configuration - 0.3% trading fee, 70% to providers, 30% to wBTC holders
(define-constant FEE_BASE u1000)
(define-constant TRADE_FEE_BPS u3) ;; 0.3%
(define-constant PROVIDER_FEE_SHARE u70) 
(define-constant WBTC_REWARD_SHARE u30)

;; Token definitions
(define-fungible-token curvedex-token)
(define-fungible-token provider-token)

;; Data maps
(define-map trading-markets
  { market-id: uint }
  {
    asset-a: principal,
    asset-b: principal,
    reserve-a: uint,
    reserve-b: uint,
    curve-factor: uint,
    total-shares: uint
  }
)

(define-map provider-positions
  { provider: principal, market-id: uint }
  { shares: uint }
)

(define-map wbtc-participants
  { participant: principal }
  { holdings: uint, last-distribution-height: uint }
)

(define-map reward-pools
  { market-id: uint }
  { accumulated: uint }
)

(define-map all-wbtc-participants-map
  { participant: principal }
  { registered: bool }
)

(define-data-var wbtc-participants-registry (list 500 principal) (list))

;; Mathematical helpers simplified
(define-read-only (square-root (n uint))
  (if (is-eq n u0)
    u0
    (let ((x0 (/ (+ n u1) u2)))
      (/ (+ x0 (/ n x0)) u2)
    )
  )
)

(define-read-only (calculate-invariant (a uint) (b uint) (curve uint))
  (let ((total (+ a b)))
    (if (is-eq total u0)
      u0
      (let
        (
          (d total)
          (amplified (* curve u2))
          (d-cubed (* d (* d d)))
          (factor1 (/ (* amplified (* a b)) d-cubed))
          (factor2 (/ amplified u2))
        )
        (/ (* d (+ u1 (- factor1 factor2))) u1)
      )
    )
  )
)

(define-read-only (solve-for-b (a uint) (invariant uint) (curve-param uint))
  (let
    (
      (amplified (* curve-param u2))
      (c (/ (* invariant (* invariant invariant)) (* u4 amplified a)))
      (b-term (+ a (/ invariant curve-param)))
      (discriminant (+ (* b-term b-term) (* u4 c)))
    )
    (/ (- (square-root discriminant) b-term) u2)
  )
)

;; Trading calculation functions
(define-read-only (calculate-trading-fee (input-amount uint))
  (* input-amount TRADE_FEE_BPS)
)

(define-read-only (compute-trade-output (reserve-a uint) (reserve-b uint) (input-amount uint) (curve-param uint))
  (let
    (
      (fee-amount (calculate-trading-fee input-amount))
      (net-input (- input-amount fee-amount))
      (new-reserve-a (+ reserve-a net-input))
      (invariant (calculate-invariant reserve-a reserve-b curve-param))
      (new-reserve-b (solve-for-b new-reserve-a invariant curve-param))
      (output-amount (- reserve-b new-reserve-b))
    )
    { input: input-amount, output: output-amount, fee: fee-amount }
  )
)

;; Input validation functions
(define-private (is-valid-market (market-id uint))
  (is-some (map-get? trading-markets { market-id: market-id }))
)

(define-private (is-valid-curve-factor (factor uint))
  (and (> factor u0) (< factor u10000))
)

;; Validate principal is not zero address
(define-private (is-valid-address (addr principal))
  (not (is-eq addr 'SP000000000000000000002Q6VF78)))

;; Market management functions
(define-public (create-market 
    (asset-a principal)
    (asset-b principal)
    (curve-factor uint)
    (market-id uint))
  (begin
    (asserts! (is-eq tx-sender PROTOCOL_ADMIN) ERR_ADMIN_ONLY)
    ;; Validate inputs
    (asserts! (not (is-valid-market market-id)) ERR_INVALID_MARKET_ID)
    (asserts! (is-valid-address asset-a) ERR_INVALID_ADDRESS)
    (asserts! (is-valid-address asset-b) ERR_INVALID_ADDRESS)
    (asserts! (is-valid-curve-factor curve-factor) ERR_INVALID_CURVE_PARAM)
    
    (map-set trading-markets
      { market-id: market-id }
      {
        asset-a: asset-a,
        asset-b: asset-b,
        reserve-a: u0,
        reserve-b: u0,
        curve-factor: curve-factor,
        total-shares: u0
      }
    )
    (ok true)
  )
)

(define-read-only (get-market-info (market-id uint))
  (map-get? trading-markets { market-id: market-id })
)

;; User-facing trade
(define-public (execute-trade 
    (market-id uint) 
    (input-token <token-trait>)
    (output-token <token-trait>)
    (input-amount uint)
    (min-output uint))
  (let
    (
      ;; Validate market-id
      (valid-market (asserts! (is-valid-market market-id) ERR_INVALID_MARKET_ID))
      (market (unwrap! (get-market-info market-id) ERR_INVALID_INPUT))
      (asset-a-principal (get asset-a market))
      (asset-b-principal (get asset-b market))
      (reserve-a (get reserve-a market))
      (reserve-b (get reserve-b market))
      (curve-param (get curve-factor market))
      ;; Determine direction of trade based on tx-sender's intent
      (is-a-to-b true)  ;; Default direction A to B
      (x reserve-a)
      (y reserve-b)
      (trade-result (compute-trade-output x y input-amount curve-param))
      (output-amount (get output trade-result))
      (fee (get fee trade-result))
      (provider-fee (/ (* fee PROVIDER_FEE_SHARE) u100))
      (wbtc-reward (/ (* fee WBTC_REWARD_SHARE) u100))
    )
    ;; Check conditions
    (asserts! (> input-amount u0) ERR_INVALID_INPUT)
    (asserts! (>= output-amount min-output) ERR_SLIPPAGE_TOO_HIGH)
    (asserts! (is-eq (contract-of input-token) asset-a-principal) ERR_ACCESS_DENIED)
    (asserts! (is-eq (contract-of output-token) asset-b-principal) ERR_ACCESS_DENIED)
    
    ;; Transfer tokens from user
    (unwrap! (contract-call? input-token transfer input-amount tx-sender (as-contract tx-sender) none) ERR_BALANCE_TOO_LOW)
    
    ;; Update market state
    (map-set trading-markets 
      { market-id: market-id } 
      (merge market {
        reserve-a: (+ reserve-a input-amount),
        reserve-b: (- reserve-b output-amount)
      })
    )
    
    ;; Update rewards
    (map-set reward-pools
      { market-id: market-id }
      { accumulated: (+ (get accumulated (default-to { accumulated: u0 } 
                   (map-get? reward-pools { market-id: market-id }))) wbtc-reward) })
    
    ;; Transfer tokens to user
    (unwrap! (as-contract (contract-call? output-token transfer output-amount (as-contract tx-sender) tx-sender none)) 
              ERR_BALANCE_TOO_LOW)
    
    (ok { output-asset: asset-b-principal, output-amount: output-amount })
  )
)

;; Add liquidity
(define-public (provide-liquidity
    (market-id uint)
    (token-a <token-trait>)
    (token-b <token-trait>)
    (amount-a uint)
    (amount-b uint)
    (min-shares uint))
  (let
    (
      ;; Validate market-id
      (valid-market (asserts! (is-valid-market market-id) ERR_INVALID_MARKET_ID))
      (market (unwrap! (get-market-info market-id) ERR_INVALID_INPUT))
      (asset-a-principal (get asset-a market))
      (asset-b-principal (get asset-b market))
      (reserve-a (get reserve-a market))
      (reserve-b (get reserve-b market))
      (total-shares (get total-shares market))
      (curve-param (get curve-factor market))
      (invariant-before (calculate-invariant reserve-a reserve-b curve-param))
      (invariant-after (calculate-invariant (+ reserve-a amount-a) (+ reserve-b amount-b) curve-param))
      (shares-to-mint (if (is-eq total-shares u0)
                            (calculate-invariant amount-a amount-b curve-param)
                            (/ (* total-shares (- invariant-after invariant-before)) invariant-before)))
    )
    (asserts! (> amount-a u0) ERR_INVALID_INPUT)
    (asserts! (> amount-b u0) ERR_INVALID_INPUT)
    (asserts! (>= shares-to-mint min-shares) ERR_SLIPPAGE_TOO_HIGH)
    (asserts! (is-eq (contract-of token-a) asset-a-principal) ERR_ACCESS_DENIED)
    (asserts! (is-eq (contract-of token-b) asset-b-principal) ERR_ACCESS_DENIED)
    
    ;; Transfer tokens
    (unwrap! (contract-call? token-a transfer amount-a tx-sender (as-contract tx-sender) none) ERR_BALANCE_TOO_LOW)
    (unwrap! (contract-call? token-b transfer amount-b tx-sender (as-contract tx-sender) none) ERR_BALANCE_TOO_LOW)
    
    ;; Update state
    (map-set trading-markets { market-id: market-id }
      (merge market {
        reserve-a: (+ reserve-a amount-a),
        reserve-b: (+ reserve-b amount-b),
        total-shares: (+ total-shares shares-to-mint)
      })
    )
    
    (map-set provider-positions
      { provider: tx-sender, market-id: market-id }
      { shares: (+ (get shares (default-to { shares: u0 } 
                   (map-get? provider-positions { provider: tx-sender, market-id: market-id }))) shares-to-mint) }
    )
    
    (unwrap! (ft-mint? provider-token shares-to-mint tx-sender) ERR_BALANCE_TOO_LOW)
    
    (ok { provider-shares: shares-to-mint })
  )
)

;; Remove liquidity function
(define-public (withdraw-liquidity
    (market-id uint)
    (token-a <token-trait>)
    (token-b <token-trait>)
    (shares-amount uint)
    (min-amount-a uint)
    (min-amount-b uint))
  (let
    (
      ;; Validate market-id
      (valid-market (asserts! (is-valid-market market-id) ERR_INVALID_MARKET_ID))
      (market (unwrap! (get-market-info market-id) ERR_INVALID_INPUT))
      (asset-a-principal (get asset-a market))
      (asset-b-principal (get asset-b market))
      (reserve-a (get reserve-a market))
      (reserve-b (get reserve-b market))
      (total-shares (get total-shares market))
      (user-position (unwrap! (map-get? provider-positions { provider: tx-sender, market-id: market-id }) ERR_BALANCE_TOO_LOW))
      (amount-a-to-return (/ (* reserve-a shares-amount) total-shares))
      (amount-b-to-return (/ (* reserve-b shares-amount) total-shares))
    )
    (asserts! (> shares-amount u0) ERR_INVALID_INPUT)
    (asserts! (>= (get shares user-position) shares-amount) ERR_BALANCE_TOO_LOW)
    (asserts! (>= amount-a-to-return min-amount-a) ERR_SLIPPAGE_TOO_HIGH)
    (asserts! (>= amount-b-to-return min-amount-b) ERR_SLIPPAGE_TOO_HIGH)
    (asserts! (is-eq (contract-of token-a) asset-a-principal) ERR_ACCESS_DENIED)
    (asserts! (is-eq (contract-of token-b) asset-b-principal) ERR_ACCESS_DENIED)
    
    ;; Burn provider tokens
    (unwrap! (ft-burn? provider-token shares-amount tx-sender) ERR_BALANCE_TOO_LOW)
    
    ;; Update market
    (map-set trading-markets 
      { market-id: market-id }
      (merge market {
        reserve-a: (- reserve-a amount-a-to-return),
        reserve-b: (- reserve-b amount-b-to-return),
        total-shares: (- total-shares shares-amount)
      })
    )
    
    ;; Update user position
    (map-set provider-positions
      { provider: tx-sender, market-id: market-id }
      { shares: (- (get shares user-position) shares-amount) }
    )
    
    ;; Return tokens
    (unwrap! (as-contract (contract-call? token-a transfer amount-a-to-return (as-contract tx-sender) tx-sender none)) ERR_BALANCE_TOO_LOW)
    (unwrap! (as-contract (contract-call? token-b transfer amount-b-to-return (as-contract tx-sender) tx-sender none)) ERR_BALANCE_TOO_LOW)
    
    (ok { amount-a: amount-a-to-return, amount-b: amount-b-to-return })
  )
)

;; Check if participant already exists in the registry
(define-read-only (participant-exists (participant principal))
  (default-to { registered: false } (map-get? all-wbtc-participants-map { participant: participant }))
)

;; Register wBTC participant
(define-public (register-wbtc-participant (participant principal) (holdings uint))
  (let
    (
      (participants-registry (var-get wbtc-participants-registry))
      (exists (get registered (participant-exists participant)))
    )
    (asserts! (is-eq tx-sender PROTOCOL_ADMIN) ERR_ADMIN_ONLY)
    (asserts! (is-valid-address participant) ERR_INVALID_ADDRESS)
    (asserts! (> holdings u0) ERR_INVALID_INPUT)
    
    ;; Update participant data
    (map-set wbtc-participants
      { participant: participant }
      { holdings: holdings, last-distribution-height: block-height }
    )
    
    ;; Only add to registry if not already in it
    (if (not exists)
      (begin
        ;; Check registry capacity
        (asserts! (< (len participants-registry) u500) ERR_CAPACITY_EXCEEDED)
        
        ;; Update participant tracking
        (map-set all-wbtc-participants-map
          { participant: participant }
          { registered: true }
        )
        
        ;; Append to registry only if not already there and we have space
        (var-set wbtc-participants-registry (unwrap! (as-max-len? (append participants-registry participant) u500) ERR_CAPACITY_EXCEEDED))
      )
      true
    )
    
    (ok true)
  )
)

;; Helper to get wBTC holdings
(define-read-only (get-wbtc-holdings (participant principal))
  (get holdings (default-to { holdings: u0, last-distribution-height: u0 } 
               (map-get? wbtc-participants { participant: participant })))
)

;; Claim rewards
(define-public (claim-distribution (market-id uint) (reward-token <token-trait>))
  (let
    (
      ;; Validate market-id
      (valid-market (asserts! (is-valid-market market-id) ERR_INVALID_MARKET_ID))
      (participant tx-sender)
      (participant-info (default-to { holdings: u0, last-distribution-height: u0 } 
                   (map-get? wbtc-participants { participant: participant })))
      (holdings (get holdings participant-info))
      (total-wbtc (fold + (map get-wbtc-holdings (var-get wbtc-participants-registry)) u0))
      (market-rewards (get accumulated (default-to { accumulated: u0 } 
                    (map-get? reward-pools { market-id: market-id }))))
      (distribution (if (is-eq total-wbtc u0) u0 (/ (* market-rewards holdings) total-wbtc)))
      (market (unwrap! (get-market-info market-id) ERR_INVALID_INPUT))
      (asset-a-principal (get asset-a market))
    )
    (asserts! (> holdings u0) ERR_BALANCE_TOO_LOW)
    (asserts! (> distribution u0) ERR_REWARD_DISTRIBUTION_FAILED)
    (asserts! (is-eq (contract-of reward-token) asset-a-principal) ERR_ACCESS_DENIED)
    
    ;; Update state
    (map-set reward-pools
      { market-id: market-id }
      { accumulated: (- market-rewards distribution) }
    )
    
    (map-set wbtc-participants
      { participant: participant }
      (merge participant-info { last-distribution-height: block-height })
    )
    
    ;; Transfer rewards
    (unwrap! (as-contract (contract-call? reward-token transfer distribution 
              (as-contract tx-sender) participant none)) 
              ERR_REWARD_DISTRIBUTION_FAILED)
    
    (ok distribution)
  )
)