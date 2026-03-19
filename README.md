# SwapRing

SwapRing is a Clarity smart contract deployed on the Stacks blockchain that benchmarks decentralized exchange (DEX) operator reliability. It provides a transparent, on-chain system for tracking and scoring registered DEX operators across three dimensions: uptime, order-fill quality, and smart-contract upgrade discipline. Scores are reported by approved oracle addresses each epoch, accumulated over time, and surfaced as a weighted composite reliability score that allows protocols, integrators, and users to compare operators objectively.

---

## Table of Contents

- [Features](#features)
- [Architecture Overview](#architecture-overview)
- [Contract Constants](#contract-constants)
- [Data Structures](#data-structures)
- [Contract Functions](#contract-functions)
  - [Owner Administration](#owner-administration)
  - [Epoch Management](#epoch-management)
  - [Operator Registration](#operator-registration)
  - [Score Reporting](#score-reporting)
  - [Score Analytics](#score-analytics)
  - [Upgrade Discipline Tracking](#upgrade-discipline-tracking)
  - [Slashing](#slashing)
  - [Leaderboard Helpers](#leaderboard-helpers)
  - [Contract Metadata](#contract-metadata)
- [Error Reference](#error-reference)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Features

- **Operator registration with bonding** — DEX operators must post a minimum collateral bond of 1 STX (1,000,000 micro-STX) to participate. The bond is held in the contract and can be slashed for discipline violations.
- **Epoch-based scoring** — Scoring is organized into discrete epochs, each spanning 144 Stacks blocks (approximately 24 hours). Only one epoch may be open at any time.
- **Three-dimensional scoring** — Each operator is evaluated on uptime (0–100), order-fill quality (0–100), and upgrade discipline (0–100) per epoch.
- **Weighted composite reliability score** — The composite score applies fixed weights: 40% uptime, 40% fill quality, and 20% upgrade discipline.
- **Approved reporter model** — Score data is submitted by owner-approved oracle principals or governance multisig addresses, preventing arbitrary manipulation.
- **One report per operator per epoch** — Duplicate reports for the same operator in the same epoch are rejected.
- **Upgrade discipline tracking** — Operators record upgrade proposals on-chain. The contract owner confirms whether the upgrade was applied, feeding into the upgrade discipline score.
- **Bond slashing** — The contract owner can slash 5% of an operator's bond for discipline violations. Slashed STX is transferred to the contract owner as a penalty treasury.
- **Pause mechanism** — The contract owner can pause all state-changing operations in an emergency.
- **Leaderboard and analytics** — Read-only functions expose per-epoch scores, lifetime averages, composite reliability scores, and an operator summary tuple designed for UI and indexer consumption.

---

## Architecture Overview

```
Contract Owner
  |-- manages reporters, epochs, pause state, slashing, upgrade confirmations

Approved Reporters (Oracles)
  |-- submit per-epoch scores for registered operators

DEX Operators
  |-- register with a bond, propose upgrades, deregister and reclaim bond

Epochs
  |-- discrete scoring windows (~24 hours each)
  |-- opened and closed by the contract owner
  |-- each operator may receive exactly one score report per epoch
```

The composite reliability score formula is:

```
composite = (uptime * 40 + fill_quality * 40 + upgrade_disc * 20) / 100
```

All three components are integers in the range 0–100, so the composite is also 0–100.

---

## Contract Constants

| Constant | Value | Description |
|---|---|---|
| `MAX-SCORE` | `100` | Maximum value for any individual score component |
| `MIN-BOND` | `1,000,000` micro-STX | Minimum bond required to register as an operator (1 STX) |
| `EPOCH-BLOCKS` | `144` blocks | Duration of one scoring epoch (~24 hours at ~10 min/block) |
| `SLASH-BPS` | `500` basis points | Fraction of bond slashed per violation (5%) |
| `BPS-DENOM` | `10,000` | Basis point denominator |
| `WEIGHT-UPTIME` | `40` | Composite score weight for uptime |
| `WEIGHT-FILL-QUALITY` | `40` | Composite score weight for order-fill quality |
| `WEIGHT-UPGRADE-DISC` | `20` | Composite score weight for upgrade discipline |

---

## Data Structures

### `operators` map

Keyed by `principal`. Stores the full lifetime record for each registered DEX operator.

| Field | Type | Description |
|---|---|---|
| `name` | `string-ascii 64` | Human-readable operator name |
| `registered-at` | `uint` | Stacks block height at registration |
| `active` | `bool` | Whether the operator is active |
| `bond` | `uint` | Remaining collateral bond in micro-STX |
| `cumulative-uptime` | `uint` | Sum of all uptime scores across epochs |
| `cumulative-fill-quality` | `uint` | Sum of all fill-quality scores |
| `cumulative-upgrade-disc` | `uint` | Sum of all upgrade-discipline scores |
| `epoch-count` | `uint` | Number of epochs for which a report was filed |
| `slashed-total` | `uint` | Cumulative micro-STX slashed from this operator |

### `epochs` map

Keyed by epoch ID (`uint`).

| Field | Type | Description |
|---|---|---|
| `start-block` | `uint` | Block height when epoch was opened |
| `end-block` | `uint` | Expected closing block (start + 144) |
| `open` | `bool` | Whether the epoch is currently accepting reports |
| `report-count` | `uint` | Total number of score reports filed in this epoch |

### `epoch-operator-scores` map

Keyed by `{ epoch-id: uint, operator: principal }`.

| Field | Type | Description |
|---|---|---|
| `uptime` | `uint` | Uptime score (0–100) |
| `fill-quality` | `uint` | Order-fill quality score (0–100) |
| `upgrade-disc` | `uint` | Upgrade discipline score (0–100) |
| `reported-by` | `principal` | Address of the reporter |
| `reported-at` | `uint` | Block height when the report was submitted |

### `upgrade-proposals` map

Keyed by operator `principal`. One pending proposal per operator at a time.

| Field | Type | Description |
|---|---|---|
| `proposed-at` | `uint` | Block height of the proposal |
| `description` | `string-ascii 256` | Description of the proposed upgrade |
| `applied` | `bool` | Whether the owner has confirmed the upgrade was applied |
| `applied-at` | `uint` | Block height of the confirmation |

---

## Contract Functions

### Owner Administration

---

#### `set-paused`

```clarity
(define-public (set-paused (paused bool)))
```

Pauses or unpauses the contract. When paused, all state-changing public functions are blocked. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| `paused` | `bool` | `true` to pause, `false` to unpause |

Returns `(ok bool)` on success.

Errors: `ERR-NOT-OWNER`, `ERR-ALREADY-PAUSED`, `ERR-ALREADY-ACTIVE`

---

#### `set-reporter`

```clarity
(define-public (set-reporter (reporter principal) (approved bool)))
```

Grants or revokes score-reporter privileges for a given principal. Approved reporters are the only addresses permitted to submit score reports.

| Parameter | Type | Description |
|---|---|---|
| `reporter` | `principal` | The address to grant or revoke reporter status |
| `approved` | `bool` | `true` to approve, `false` to revoke |

Returns `(ok bool)` on success.

Errors: `ERR-NOT-OWNER`

---

### Epoch Management

---

#### `open-epoch`

```clarity
(define-public (open-epoch))
```

Opens a new scoring epoch. The epoch ID is auto-incremented. A new epoch cannot be opened while the previous epoch is still open. Only the contract owner can call this function.

Returns `(ok uint)` containing the new epoch ID on success.

Errors: `ERR-NOT-OWNER`, `ERR-EPOCH-OPEN`, `u199` (contract paused)

---

#### `close-epoch`

```clarity
(define-public (close-epoch))
```

Closes the currently open epoch. After closing, no further score reports are accepted for that epoch. Only the contract owner can call this function.

Returns `(ok uint)` containing the closed epoch ID on success.

Errors: `ERR-NOT-OWNER`, `ERR-NO-EPOCH`, `ERR-EPOCH-CLOSED`

---

#### `get-epoch`

```clarity
(define-read-only (get-epoch (epoch-id uint)))
```

Returns the metadata for the specified epoch, or `none` if it does not exist.

---

#### `get-current-epoch-id`

```clarity
(define-read-only (get-current-epoch-id))
```

Returns the ID of the most recently opened epoch as a `uint`.

---

### Operator Registration

---

#### `register-operator`

```clarity
(define-public (register-operator (name (string-ascii 64))))
```

Registers the transaction sender as a DEX operator. The caller must hold at least `MIN-BOND` (1,000,000 micro-STX) in their wallet. That amount is transferred to the contract as collateral.

| Parameter | Type | Description |
|---|---|---|
| `name` | `string-ascii 64` | Human-readable display name for the operator |

Returns `(ok principal)` (the caller's address) on success.

Errors: `ERR-ALREADY-REGISTERED`, `ERR-BOND-TOO-LOW`, `ERR-TRANSFER-FAILED`

---

#### `deregister-operator`

```clarity
(define-public (deregister-operator))
```

Deregisters the transaction sender from the registry and returns any remaining bond balance. The operator's historical data is deleted from the map.

Returns `(ok uint)` containing the refunded bond amount on success.

Errors: `ERR-NOT-REGISTERED`

---

#### `get-operator`

```clarity
(define-read-only (get-operator (operator principal)))
```

Returns the raw operator record for the given principal, or `none` if not registered.

---

### Score Reporting

---

#### `report-scores`

```clarity
(define-public (report-scores
    (operator      principal)
    (uptime        uint)
    (fill-quality  uint)
    (upgrade-disc  uint)))
```

Submits an epoch score report for a registered operator. The caller must be an approved reporter. Each operator may receive at most one report per epoch. Scores are accumulated into the operator's lifetime cumulative totals, and the epoch's report counter is incremented.

| Parameter | Type | Description |
|---|---|---|
| `operator` | `principal` | The operator being scored |
| `uptime` | `uint` | Uptime score for the epoch (0–100) |
| `fill-quality` | `uint` | Order-fill quality score for the epoch (0–100) |
| `upgrade-disc` | `uint` | Upgrade discipline score for the epoch (0–100) |

Returns `(ok uint)` containing the composite score for this report on success.

Errors: `ERR-NOT-AUTHORIZED`, `ERR-NOT-REGISTERED`, `ERR-INVALID-SCORE`, `ERR-NO-EPOCH`, `ERR-EPOCH-CLOSED`, `ERR-DUPLICATE-REPORT`

---

#### `get-score-report`

```clarity
(define-read-only (get-score-report (epoch-id uint) (operator principal)))
```

Returns the score report for a specific operator in a specific epoch, or `none` if no report exists.

---

### Score Analytics

All analytics functions return `(some uint)` if the operator is registered, or `none` if not found. If an operator has no epoch data yet, the returned value is `(some u0)`.

---

#### `get-avg-uptime`

```clarity
(define-read-only (get-avg-uptime (operator principal)))
```

Returns the operator's average uptime score (0–100) across all reported epochs.

---

#### `get-avg-fill-quality`

```clarity
(define-read-only (get-avg-fill-quality (operator principal)))
```

Returns the operator's average order-fill quality score (0–100) across all reported epochs.

---

#### `get-avg-upgrade-disc`

```clarity
(define-read-only (get-avg-upgrade-disc (operator principal)))
```

Returns the operator's average upgrade discipline score (0–100) across all reported epochs.

---

#### `get-reliability-score`

```clarity
(define-read-only (get-reliability-score (operator principal)))
```

Returns the operator's overall composite reliability score (0–100), calculated as the weighted average of the three lifetime average scores using the formula:

```
(avg_uptime * 40 + avg_fill_quality * 40 + avg_upgrade_disc * 20) / 100
```

---

### Upgrade Discipline Tracking

---

#### `propose-upgrade`

```clarity
(define-public (propose-upgrade (description (string-ascii 256))))
```

Allows a registered operator to record an on-chain upgrade proposal. Only one pending proposal per operator is stored at a time. A new call overwrites any existing proposal.

| Parameter | Type | Description |
|---|---|---|
| `description` | `string-ascii 256` | Description of the planned contract upgrade |

Returns `(ok uint)` containing the block height of the proposal on success.

Errors: `ERR-NOT-REGISTERED`

---

#### `confirm-upgrade-applied`

```clarity
(define-public (confirm-upgrade-applied (operator principal)))
```

Called by the contract owner to confirm that an operator's previously proposed upgrade was applied on-chain. This enables reporters to award a high upgrade discipline score for the epoch in which the upgrade occurred.

| Parameter | Type | Description |
|---|---|---|
| `operator` | `principal` | The operator whose proposal is being confirmed |

Returns `(ok uint)` containing the confirmation block height on success.

Errors: `ERR-NOT-OWNER`, `ERR-NOT-REGISTERED`, `ERR-INVALID-PARAM` (no proposal found)

---

#### `get-upgrade-proposal`

```clarity
(define-read-only (get-upgrade-proposal (operator principal)))
```

Returns the current upgrade proposal record for the given operator, or `none` if no proposal exists.

---

### Slashing

---

#### `slash-operator`

```clarity
(define-public (slash-operator (operator principal)))
```

Slashes 5% (`SLASH-BPS = 500` basis points) of the operator's remaining bond for a discipline violation. The slashed STX is transferred to the contract owner's address as a penalty treasury. The operator's bond is reduced and their `slashed-total` is incremented. Only the contract owner can initiate a slash.

| Parameter | Type | Description |
|---|---|---|
| `operator` | `principal` | The operator to slash |

Returns `(ok uint)` containing the amount of micro-STX slashed on success.

Errors: `ERR-NOT-OWNER`, `ERR-NOT-REGISTERED`, `ERR-NOT-SLASHABLE` (bond is zero)

---

### Leaderboard Helpers

---

#### `compare-operators`

```clarity
(define-read-only (compare-operators (op-a principal) (op-b principal)))
```

Compares two operators by their composite reliability scores and returns the principal with the higher score. In the case of a tie, `op-a` is returned.

| Parameter | Type | Description |
|---|---|---|
| `op-a` | `principal` | First operator to compare |
| `op-b` | `principal` | Second operator to compare |

Returns `principal`.

---

#### `get-operator-summary`

```clarity
(define-read-only (get-operator-summary (operator principal)))
```

Returns a comprehensive summary tuple for the given operator, suitable for UI rendering and indexer queries. Returns `none` if the operator is not registered.

The returned tuple contains:

| Field | Type | Description |
|---|---|---|
| `name` | `string-ascii 64` | Operator display name |
| `active` | `bool` | Active status |
| `bond` | `uint` | Remaining bond in micro-STX |
| `epoch-count` | `uint` | Number of scored epochs |
| `avg-uptime` | `uint` | Average uptime score (0–100) |
| `avg-fill-quality` | `uint` | Average fill-quality score (0–100) |
| `avg-upgrade-disc` | `uint` | Average upgrade discipline score (0–100) |
| `reliability-score` | `uint` | Weighted composite score (0–100) |
| `slashed-total` | `uint` | Total micro-STX slashed to date |

---

### Contract Metadata

---

#### `get-contract-info`

```clarity
(define-read-only (get-contract-info))
```

Returns a static metadata tuple describing the contract's current configuration.

| Field | Description |
|---|---|
| `name` | `"SwapRing"` |
| `version` | `"1.0.0"` |
| `owner` | The principal that deployed the contract |
| `paused` | Current pause state |
| `current-epoch` | The most recently opened epoch ID |
| `min-bond` | Minimum bond required for registration (micro-STX) |
| `epoch-blocks` | Number of blocks per epoch |

---

## Error Reference

| Constant | Code | Description |
|---|---|---|
| `ERR-NOT-OWNER` | `u100` | Caller is not the contract owner |
| `ERR-NOT-AUTHORIZED` | `u101` | Caller is not an approved reporter |
| `ERR-ALREADY-REGISTERED` | `u102` | Operator is already registered |
| `ERR-NOT-REGISTERED` | `u103` | Operator is not registered |
| `ERR-INVALID-SCORE` | `u104` | Score value exceeds the maximum of 100 |
| `ERR-INVALID-PARAM` | `u105` | A required parameter or record is missing |
| `ERR-ALREADY-ACTIVE` | `u106` | Cannot unpause a contract that is not paused |
| `ERR-ALREADY-PAUSED` | `u107` | Cannot pause a contract that is already paused |
| `ERR-EPOCH-OPEN` | `u108` | Cannot open a new epoch while one is already open |
| `ERR-NO-EPOCH` | `u109` | No epoch has been opened yet, or epoch does not exist |
| `ERR-EPOCH-CLOSED` | `u110` | Cannot submit a report to a closed epoch |
| `ERR-DUPLICATE-REPORT` | `u111` | A report for this operator in this epoch already exists |
| `ERR-BOND-TOO-LOW` | `u112` | Caller's STX balance is below the minimum bond |
| `ERR-SLASH-OVERFLOW` | `u113` | Slash calculation overflow (reserved) |
| `ERR-TRANSFER-FAILED` | `u114` | STX transfer failed |
| `ERR-NOT-SLASHABLE` | `u115` | Operator bond is zero; nothing to slash |
| _(contract paused)_ | `u199` | Contract is currently paused |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (optional, for integration tests)
- A funded Stacks wallet for mainnet or testnet deployments

### Install Clarinet

**macOS (Homebrew):**

```bash
brew install clarinet
```

**Linux / Windows (via cargo):**

```bash
cargo install clarinet
```

**Verify installation:**

```bash
clarinet --version
```

### Clone the Repository

```bash
git clone https://github.com/your-org/swapring.git
cd swapring
```

### Initialize the Clarinet Project

If the project was not already initialized with Clarinet, run:

```bash
clarinet new swapring
cd swapring
```

Place the contract file at `contracts/swapring.clar`.

Register the contract in `Clarinet.toml`:

```toml
[contracts.swapring]
path = "contracts/swapring.clar"
clarity_version = 2
epoch = "2.5"
```

### Check the Contract

```bash
clarinet check
```

This performs static analysis and reports any syntax or type errors in the Clarity source.

---

## Running Tests

### Clarinet Console (Interactive)

```bash
clarinet console
```

Example session:

```clarity
;; Open the first epoch
(contract-call? .swapring open-epoch)

;; Register an operator (assumes the deployer is calling)
(contract-call? .swapring register-operator "AcmeDEX")

;; Approve a reporter
(contract-call? .swapring set-reporter 'ST1REPORTER... true)

;; Submit scores (as the approved reporter)
(contract-call? .swapring report-scores 'ST1OPERATOR... u95 u88 u100)

;; Read the composite reliability score
(contract-call? .swapring get-reliability-score 'ST1OPERATOR...)
```

### Automated Unit Tests

Write tests in the `tests/` directory using Clarinet's Vitest integration:

```bash
clarinet test
```

To run with coverage:

```bash
clarinet test --coverage
```

---

## Deployment

### Testnet Deployment

1. Configure your deployer account in `settings/Testnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twelve word seed phrase here ..."
```

2. Deploy to the Stacks testnet:

```bash
clarinet deployments apply --testnet
```

3. Confirm deployment using the Hiro Explorer:

```
https://explorer.hiro.so/txid/<TX_ID>?chain=testnet
```

### Mainnet Deployment

1. Configure your deployer account in `settings/Mainnet.toml`:

```toml
[accounts.deployer]
mnemonic = "your twelve word seed phrase here ..."
```

2. Review the generated deployment plan:

```bash
clarinet deployments generate --mainnet
```

3. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

4. Confirm the contract is live on the Hiro Explorer:

```
https://explorer.hiro.so/txid/<TX_ID>?chain=mainnet
```

### Post-Deployment Setup

After deployment, perform the following initialization steps in order:

1. **Approve at least one reporter oracle:**

```clarity
(contract-call? .swapring set-reporter 'SP_ORACLE_ADDRESS true)
```

2. **Open the first scoring epoch:**

```clarity
(contract-call? .swapring open-epoch)
```

3. **Notify operators to register** with a minimum bond of 1 STX:

```clarity
(contract-call? .swapring register-operator "OperatorName")
```

4. **Submit reports each epoch** through the approved oracle, then close the epoch when done:

```clarity
(contract-call? .swapring close-epoch)
```

---

## Security Considerations

- **Contract owner privilege** — The deployer address is hardcoded as `CONTRACT-OWNER` at deploy time using `tx-sender`. Ensure the deploying wallet is a secure multisig or governance contract for production use.
- **Reporter trust model** — All score data originates from approved reporters. Compromising a reporter address allows arbitrary score manipulation. Use hardware-secured oracle addresses and rotate them via `set-reporter` if needed.
- **Bond slashing** — Slashed funds are sent to `CONTRACT-OWNER`. Ensure the owner address is a treasury contract with appropriate access controls rather than an individual wallet.
- **Deregistration bond refund** — The `deregister-operator` function contains a known placeholder bug in the refund transfer (`as-contract (stx-transfer? ... tx-sender (as-contract tx-sender))`). Audit this path carefully before production deployment; the refund destination should be the operator's address, not the contract itself.
- **No time-based epoch enforcement** — The contract does not automatically close epochs when `end-block` is reached. This is entirely owner-driven. Late closings mean reporters can continue submitting data past the intended epoch window.
- **Single proposal overwrite** — Calling `propose-upgrade` again overwrites any existing pending proposal with no history retained. Operators and auditors should monitor the chain for proposal events independently.
- **Composite score integer division** — All score arithmetic uses integer division, which truncates fractional results. This is consistent across the contract but should be understood when interpreting scores near boundaries.

---

## License

This project is released under the MIT License. See `LICENSE` for details.