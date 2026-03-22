# LaunchPad

A milestone-based startup funding escrow contract built on the Stacks blockchain. Investor capital is locked in escrow and released to founders only as verified milestones are approved by a trusted arbiter. Backers stay protected; founders get funded incrementally as they deliver results.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Roles](#roles)
- [Campaign Lifecycle](#campaign-lifecycle)
- [Status Reference](#status-reference)
- [Contract Functions](#contract-functions)
  - [Read-Only Functions](#read-only-functions)
  - [Campaign Management](#campaign-management)
  - [Investing](#investing)
  - [Milestone Management](#milestone-management)
  - [Refunds](#refunds)
  - [Admin and Emergency](#admin-and-emergency)
- [Error Reference](#error-reference)
- [Installation](#installation)
- [Deployment](#deployment)
- [Security Considerations](#security-considerations)

---

## Overview

LaunchPad lets founders raise STX from investors against a set of pre-declared milestones. Capital sits in the contract and is paid out only when an independent arbiter confirms that each milestone has been reached. If a campaign never hits its funding goal, or if it is cancelled before activation, investors reclaim their full contributions. Emergency controls allow the platform owner to intervene in exceptional circumstances while keeping investor protections intact.

---

## Features

- Milestone-gated fund release — founders receive capital in tranches, not all at once
- Escrow-backed investor protection — funds cannot leave the contract without arbiter sign-off
- Configurable percentage splits across up to ten milestones
- Deadline-based campaign expiry with automatic failure marking
- Full refund path for failed and cancelled campaigns
- Pro-rata emergency refund when a campaign is force-cancelled after partial milestone completion
- Re-entrancy guard on all refund operations
- Self-funding prevention (founders cannot back their own campaigns; founders cannot be their own arbiter)
- One contribution per investor per campaign to simplify accounting

---

## Roles

| Role | Description |
|---|---|
| contract-owner | Deploys the contract and acts as platform administrator. Can cancel any open or active campaign in an emergency. |
| founder | Creates a campaign, declares milestones, and submits milestone completions. Receives released funds as milestones are approved. |
| investor | Backs an open campaign by transferring STX into escrow. Eligible for refunds if the campaign fails or is cancelled. |
| arbiter | Trusted third party assigned per campaign. Reviews submitted milestones and either approves (triggering a payout) or rejects them. |

---

## Campaign Lifecycle

```
                    ┌─────────────────────────────────────────┐
                    │                                         │
  create-campaign   │  OPEN  ──── goal met ────▶  ACTIVE      │
                    │   │                           │         │
                    │   ├── deadline passes ──▶  FAILED       │
                    │   │                                     │
                    │   └── cancel-campaign ──▶ CANCELLED     │
                    │                           │             │
                    │                           ├── emergency-cancel
                    │                           │             │
                    │                  all milestones approved │
                    │                           │             │
                    │                        SUCCEEDED        │
                    └─────────────────────────────────────────┘
```

1. **Founder** calls `create-campaign` with a funding goal, deadline, arbiter address, and a list of milestones each with a percentage share summing to 100.
2. **Investors** call `invest` to contribute STX before the deadline. Funds are transferred immediately into the contract.
3. When the accumulated contributions reach the funding goal the campaign automatically transitions from **OPEN** to **ACTIVE**.
4. **Founder** calls `submit-milestone` for each completed milestone.
5. **Arbiter** calls `approve-milestone` or `reject-milestone`. Approval triggers an immediate STX transfer to the founder for the proportional share.
6. Once all milestones are approved the campaign transitions to **SUCCEEDED**.
7. If the deadline passes before the goal is reached, anyone can call `mark-failed`. Investors may then call `refund` to reclaim their contributions.
8. A founder or the contract owner may call `cancel-campaign` on an OPEN campaign at any time. The contract owner may call `emergency-cancel` on any OPEN or ACTIVE campaign.

---

## Status Reference

### Campaign Statuses

| Value | Constant | Meaning |
|---|---|---|
| `u0` | STATUS-OPEN | Accepting contributions; goal not yet reached |
| `u1` | STATUS-ACTIVE | Funding goal met; milestone delivery in progress |
| `u2` | STATUS-SUCCEEDED | All milestones approved; fully funded |
| `u3` | STATUS-FAILED | Deadline passed without reaching the funding goal |
| `u4` | STATUS-CANCELLED | Cancelled by the founder, owner, or emergency action |

### Milestone Statuses

| Value | Constant | Meaning |
|---|---|---|
| `u0` | MS-PENDING | Not yet submitted by the founder |
| `u1` | MS-SUBMITTED | Founder has claimed completion; awaiting arbiter review |
| `u2` | MS-APPROVED | Arbiter confirmed; proportional funds released |
| `u3` | MS-REJECTED | Arbiter rejected; founder may resubmit |

---

## Contract Functions

### Read-Only Functions

---

#### `get-campaign`

```clarity
(get-campaign (campaign-id uint))
```

Returns the full campaign record for the given ID, or `none` if it does not exist.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The unique campaign identifier |

**Returns:** `(optional { founder, arbiter, title, description, funding-goal, total-raised, escrowed, released, milestone-count, milestones-done, deadline, status, created-at })`

---

#### `get-milestone`

```clarity
(get-milestone (campaign-id uint) (milestone-index uint))
```

Returns the milestone record at the specified index within a campaign.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |
| milestone-index | uint | Zero-based index of the milestone |

**Returns:** `(optional { title, description, pct-release, status, submitted-at, approved-at })`

---

#### `get-contribution`

```clarity
(get-contribution (campaign-id uint) (investor principal))
```

Returns the contribution record for a specific investor in a specific campaign.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |
| investor | principal | The investor's Stacks address |

**Returns:** `(optional { amount, refunded })`

---

#### `get-campaign-count`

```clarity
(get-campaign-count)
```

Returns the total number of campaigns ever created (the current nonce value).

**Returns:** `uint`

---

#### `is-campaign-open`

```clarity
(is-campaign-open (campaign-id uint))
```

Returns `true` if the campaign exists and its status is OPEN.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Returns:** `bool`

---

#### `is-campaign-active`

```clarity
(is-campaign-active (campaign-id uint))
```

Returns `true` if the campaign exists and its status is ACTIVE.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Returns:** `bool`

---

### Campaign Management

---

#### `create-campaign`

```clarity
(create-campaign
  (title           (string-ascii 80))
  (description     (string-ascii 256))
  (funding-goal    uint)
  (deadline        uint)
  (arbiter         principal)
  (milestone-titles (list 10 (string-ascii 80)))
  (milestone-descs  (list 10 (string-ascii 256)))
  (milestone-pcts   (list 10 uint))
)
```

Creates a new campaign and stores all associated milestone records. The caller becomes the founder.

| Parameter | Type | Description |
|---|---|---|
| title | string-ascii 80 | Short human-readable campaign name |
| description | string-ascii 256 | Brief summary of the campaign |
| funding-goal | uint | Minimum amount in micro-STX required to activate the campaign |
| deadline | uint | Stacks block height after which an unfunded campaign can be marked failed |
| arbiter | principal | Address of the trusted milestone verifier; must differ from the founder |
| milestone-titles | list of up to 10 strings | Title for each milestone |
| milestone-descs | list of up to 10 strings | Description for each milestone |
| milestone-pcts | list of up to 10 uints | Integer percentage of total raised to release on approval; must sum to exactly 100 |

**Validations:**
- `funding-goal` must be greater than zero
- `deadline` must be a future block height
- At least one milestone must be supplied; no more than ten
- All three milestone lists must have identical lengths
- Percentages must sum to exactly 100
- The arbiter address must differ from the founder's address

**Returns:** `(ok uint)` — the newly assigned campaign ID

---

#### `mark-failed`

```clarity
(mark-failed (campaign-id uint))
```

Transitions an OPEN campaign to FAILED once its deadline has passed without the funding goal being reached. Anyone may call this function; no privileged role is required.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Validations:**
- Campaign must exist and be in OPEN status
- Current block height must be greater than the campaign deadline

**Returns:** `(ok true)`

---

#### `cancel-campaign`

```clarity
(cancel-campaign (campaign-id uint))
```

Cancels an OPEN campaign before its funding goal has been met. Only the founder or the contract owner may cancel.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Validations:**
- Caller must be the founder or the contract owner
- Campaign must be in OPEN status (not yet activated)

**Returns:** `(ok true)`

---

### Investing

---

#### `invest`

```clarity
(invest (campaign-id uint) (amount uint))
```

Backs a campaign by transferring STX from the caller into the contract escrow. Each investor may contribute to a campaign only once. If this contribution causes the total raised to meet or exceed the funding goal, the campaign is immediately promoted to ACTIVE.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign to back |
| amount | uint | Amount in micro-STX to contribute |

**Validations:**
- Amount must be greater than zero
- Campaign must be in OPEN status
- Current block height must not exceed the campaign deadline
- Caller must not be the campaign founder
- Caller must not have already contributed to this campaign

**Returns:** `(ok true)`

---

### Milestone Management

---

#### `submit-milestone`

```clarity
(submit-milestone (campaign-id uint) (milestone-index uint))
```

Called by the founder to declare that a specific milestone has been completed. The milestone moves to SUBMITTED status and awaits arbiter review. A previously rejected milestone may be resubmitted.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |
| milestone-index | uint | Zero-based index of the milestone being submitted |

**Validations:**
- Caller must be the campaign founder
- Campaign must be in ACTIVE status
- Milestone must be in PENDING or REJECTED status

**Returns:** `(ok true)`

---

#### `approve-milestone`

```clarity
(approve-milestone (campaign-id uint) (milestone-index uint))
```

Called by the arbiter to confirm that a submitted milestone has been completed. Immediately transfers the milestone's proportional share of total-raised to the founder. If this is the final milestone, the campaign transitions to SUCCEEDED.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |
| milestone-index | uint | Zero-based index of the milestone being approved |

**Validations:**
- Caller must be the campaign arbiter
- Campaign must be in ACTIVE status
- Milestone must be in SUBMITTED status

**Returns:** `(ok uint)` — the amount in micro-STX released to the founder

---

#### `reject-milestone`

```clarity
(reject-milestone (campaign-id uint) (milestone-index uint))
```

Called by the arbiter to reject a submitted milestone. No funds are moved. The milestone returns to a state from which the founder may resubmit.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |
| milestone-index | uint | Zero-based index of the milestone being rejected |

**Validations:**
- Caller must be the campaign arbiter
- Campaign must be in ACTIVE status
- Milestone must be in SUBMITTED status

**Returns:** `(ok true)`

---

### Refunds

---

#### `refund`

```clarity
(refund (campaign-id uint))
```

Allows an investor to reclaim their full original contribution from a FAILED or CANCELLED campaign. Intended for campaigns that never reached the funding goal, or that were cancelled while still OPEN.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Validations:**
- Campaign must be in FAILED or CANCELLED status
- Caller must have a contribution record for this campaign
- Contribution must not already have been refunded
- Contribution amount must be greater than zero

**Returns:** `(ok uint)` — the refund amount in micro-STX

---

#### `emergency-refund`

```clarity
(emergency-refund (campaign-id uint))
```

Allows an investor to reclaim a pro-rata share of the remaining escrow after an ACTIVE campaign has been force-cancelled via `emergency-cancel`. Because some milestones may have already been paid out, each investor receives a proportional share of whatever STX remains locked rather than their original full contribution.

The pro-rata calculation is:

```
pro-rata = (escrowed * investor-contribution) / total-raised
```

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Validations:**
- Campaign must be in CANCELLED status
- Caller must have a contribution record for this campaign
- Contribution must not already have been refunded
- Calculated pro-rata share must be greater than zero

**Returns:** `(ok uint)` — the pro-rata refund amount in micro-STX

---

### Admin and Emergency

---

#### `emergency-cancel`

```clarity
(emergency-cancel (campaign-id uint))
```

Allows the contract owner to force-cancel any OPEN or ACTIVE campaign. Once cancelled, investors may claim their refunds via `refund` (for OPEN campaigns) or `emergency-refund` (for previously ACTIVE campaigns). Any funds already released to the founder for completed milestones are not clawed back.

| Parameter | Type | Description |
|---|---|---|
| campaign-id | uint | The campaign identifier |

**Validations:**
- Caller must be the contract owner
- Campaign must be in OPEN or ACTIVE status

**Returns:** `(ok true)`

---

## Error Reference

| Error Constant | Code | Trigger Condition |
|---|---|---|
| ERR-NOT-OWNER | u100 | Caller is not the contract owner |
| ERR-NOT-FOUNDER | u101 | Caller is not the campaign founder |
| ERR-NOT-ARBITER | u102 | Caller is not the campaign arbiter |
| ERR-NOT-INVESTOR | u103 | Caller has no contribution record for the campaign |
| ERR-CAMPAIGN-NOT-FOUND | u104 | No campaign exists with the given ID |
| ERR-CAMPAIGN-ACTIVE | u105 | Operation requires the campaign to not be active |
| ERR-CAMPAIGN-NOT-ACTIVE | u106 | Operation requires the campaign to be active |
| ERR-CAMPAIGN-CLOSED | u107 | Campaign is already in a terminal state |
| ERR-CAMPAIGN-NOT-CLOSED | u108 | Operation requires the campaign to be in a closed state |
| ERR-FUNDING-GOAL-MET | u109 | Funding goal has already been reached |
| ERR-FUNDING-GOAL-NOT-MET | u110 | Funding goal has not been reached |
| ERR-DEADLINE-PASSED | u111 | The campaign deadline has already passed |
| ERR-DEADLINE-NOT-PASSED | u112 | The campaign deadline has not yet passed |
| ERR-MILESTONE-NOT-FOUND | u113 | No milestone exists at the given index |
| ERR-MILESTONE-DONE | u114 | Milestone has already been approved |
| ERR-MILESTONE-NOT-PENDING | u115 | Milestone is not in the expected status for this operation |
| ERR-ZERO-AMOUNT | u116 | Contribution amount must be greater than zero |
| ERR-ZERO-GOAL | u117 | Funding goal must be greater than zero |
| ERR-BAD-MILESTONE-COUNT | u118 | Milestone lists are invalid (count, length mismatch, or percentages do not sum to 100) |
| ERR-ALREADY-BACKED | u119 | Investor has already contributed to this campaign |
| ERR-NOTHING-TO-REFUND | u120 | No refundable balance exists for this investor |
| ERR-ALREADY-REFUNDED | u121 | Investor has already claimed their refund |
| ERR-TRANSFER-FAILED | u122 | STX transfer failed |
| ERR-SELF-FUND | u123 | Founder attempted to invest in their own campaign or set themselves as arbiter |

---

## Installation

### Prerequisites

- [Node.js](https://nodejs.org) v18 or later
- [Clarinet](https://github.com/hirosystems/clarinet) v2 or later

### Install Clarinet

**macOS via Homebrew:**

```bash
brew install clarinet
```

**Linux / macOS via install script:**

```bash
curl -L https://github.com/hirosystems/clarinet/releases/latest/download/clarinet-linux-x64.tar.gz | tar -xz
sudo mv clarinet /usr/local/bin
```

**Verify installation:**

```bash
clarinet --version
```

### Clone and Set Up the Project

```bash
git clone <repository-url>
cd launchpad
clarinet check
```

`clarinet check` parses and type-checks all Clarity contracts in the project without deploying them.

---

## Deployment

### Local Development (Devnet)

Start a local Stacks blockchain node:

```bash
clarinet devnet start
```

This launches a local environment with pre-funded accounts you can use as the contract owner, founder, investor, and arbiter.

### Run Tests

```bash
clarinet test
```

### Interactive Console

The Clarinet console lets you call contract functions interactively against the local chain:

```bash
clarinet console
```

Example session — create a campaign with two milestones:

```clarity
(contract-call? .launchpad create-campaign
  "My Startup"
  "Building the next generation platform"
  u5000000000
  u1000
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG
  (list "MVP Launch" "Beta Release")
  (list "Ship the minimum viable product" "Onboard 100 beta users")
  (list u50 u50)
)
```

### Testnet Deployment

1. Configure your deployer account in `settings/Devnet.toml` or create `settings/Testnet.toml` with your mnemonic.

2. Deploy to the Stacks testnet:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

3. Verify the deployment on the [Stacks testnet explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet Deployment

1. Create `settings/Mainnet.toml` with your production deployer mnemonic. Keep this file out of version control.

2. Generate and review the deployment plan:

```bash
clarinet deployments generate --mainnet
```

3. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

4. Confirm the contract on the [Stacks mainnet explorer](https://explorer.hiro.so).

---

## Security Considerations

- **Re-entrancy guard:** The `refund` and `emergency-refund` functions mark contributions as refunded before executing the STX transfer, preventing re-entrancy attacks.
- **Self-dealing prevention:** A founder cannot invest in their own campaign (`ERR-SELF-FUND`) and cannot designate themselves as the arbiter.
- **Single contribution per investor:** Prevents double-counting and simplifies refund accounting.
- **Percentage integrity:** Milestone percentages must sum to exactly 100 at creation time. This ensures that the full escrowed amount is accounted for across all milestones with no remainder or shortfall.
- **Arbiter independence:** The arbiter is set per-campaign at creation and cannot be changed after the fact. Choose a neutral, trusted third party before launching.
- **Emergency powers scope:** The contract owner's emergency cancel does not claw back already-released funds. Founders keep earnings for milestones legitimately completed before the emergency.
- **Deadline enforcement:** The `deadline` parameter is a Stacks block height, not a wall-clock timestamp. Plan for approximately 10-minute average block times on mainnet.