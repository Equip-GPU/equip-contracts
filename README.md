<p align="center">
  <img src=".github/assets/logo-equip.png" alt="EQUIP logo" width="112" height="112" />
</p>

<h1 align="center">equip-contracts</h1>

<p align="center">
  <b>AI equity in, GPU power out.</b><br />
  <i>Solidity contracts behind EQUIP: a USDG escrow that pays GPU providers only for compute that was delivered.</i>
</p>

<p align="center">
  <a href="https://equipgpu.com">Website</a> ·
  <a href="https://equipgpu.com/docs">Docs</a> ·
  <a href="https://x.com/EquipGPU">X</a> ·
  <a href="https://github.com/Equip-GPU/equip-backend">equip-backend</a> ·
  <a href="https://github.com/Equip-GPU/equip-web">equip-web</a>
</p>

<p align="center">
  <img alt="Network" src="https://img.shields.io/badge/network-Robinhood%20Chain%204663-9fc5df?style=flat-square&labelColor=091016" />
  <img alt="Solidity" src="https://img.shields.io/badge/solidity-0.8.39-b4c5d2?style=flat-square&labelColor=091016" />
  <img alt="Foundry" src="https://img.shields.io/badge/built%20with-Foundry-fbfbf9?style=flat-square&labelColor=091016" />
  <img alt="OpenZeppelin" src="https://img.shields.io/badge/OpenZeppelin-5.x-467aa2?style=flat-square&labelColor=091016" />
  <img alt="CI" src="https://github.com/Equip-GPU/equip-contracts/actions/workflows/ci.yml/badge.svg" />
</p>

> EQUIP is an independent project. It is not affiliated with any company whose shares are referenced by a stock token,
> and it does not issue securities or provide investment advice. $EQUIP has not launched and no token contract exists.

---

## Overview

EQUIP is a GPU compute marketplace on Robinhood Chain. Buyers pay in USDG, with a tokenized stock that is swapped to
USDG at checkout, or with USDG borrowed on Morpho from their own wallet. Every payment goes into **`GpuEscrow`**, not
to a person. The provider is paid per hour of compute actually delivered, and unused hours go back to the buyer.

This repository holds the three contracts, their tests, the deployment scripts and the deployment records.

| Contract | Role |
|---|---|
| **`GpuEscrow`** | Holds each order. Billing starts on `confirmStart`; elapsed hours release to the provider, unused hours are refunded on stop, expiry or a failed start, and a dispute freezes the unreleased balance until it is resolved. UUPS proxy. |
| **`PayRouter`** | Stock-token checkout. Pulls the token, swaps it through an allowlisted 0x target, enforces the minimum USDG out, funds the escrow and returns any surplus, all in one transaction. UUPS proxy. |
| **`ProviderRegistry`** | Providers, payout addresses and SKUs (price per GPU-hour, max units, active flag). Payout changes are two-step: proposed by operations, accepted by governance. |

## Order lifecycle

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Pending: createOrder (USDG in escrow)
    Pending --> Active: confirmStart (instance reachable)
    Pending --> Cancelled: failed start or start timeout
    Active --> Active: release (elapsed hours)
    Active --> Stopped: stop (buyer or provisioner)
    Active --> Completed: finalize (full duration)
    Active --> Disputed: openDispute
    Stopped --> Disputed: openDispute (within window)
    Completed --> Disputed: openDispute (within window)
    Disputed --> Resolved: resolveDispute
    Cancelled --> [*]
    Resolved --> [*]
```

| State | Meaning |
|---|---|
| **Pending** | Paid into escrow, waiting for the instance to start |
| **Active** | Instance running; billed per started hour |
| **Stopped** | Ended early by the buyer or the provisioner; unused hours refunded |
| **Completed** | Full duration delivered |
| **Cancelled** | Never started; refunded in full |
| **Disputed / Resolved** | Opened by the buyer within the dispute window; the unreleased balance is held until the dispute resolver splits it |

Every order needs an **EIP-712 order permit** (`EQUIP GpuEscrow`) signed by the admission signer. The permit binds the
buyer, SKU, units, hours, price and a one-time nonce, so capacity is reserved before any money moves.

## Protocol parameters (mainnet)

Read from `GpuEscrow.params()` on chain 4663.

| Parameter | Value |
|---|---|
| Marketplace fee | 8% of the order, taken from the provider payout (contract maximum 20%) |
| Billing unit | 1 hour, minimum 1 billed hour |
| Maximum duration | 720 hours |
| Start timeout | 30 minutes |
| Release delay | 1 hour |
| Dispute window | 24 hours |
| Order caps | 150 USDG per order, 300 USDG per wallet per day |
| Settlement token | USDG `0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168` |

## Governance and roles

```mermaid
flowchart LR
    G[Governance Safe<br/>3 of 5] -->|schedule · execute| T[TimelockController<br/>48 h]
    T -->|admin: upgrades,<br/>parameters, allowlist| E[GpuEscrow]
    T --> R[PayRouter]
    T --> PR[ProviderRegistry]
    G -->|unpause · resolve disputes| E
    P[Pauser Safe<br/>2 of 3] -->|pause| E & R
    O[Operations Safe<br/>2 of 3] -->|catalog, treasury| PR
    K[Provisioner<br/>KMS key] -->|confirmStart · release · stop| E
    A[Admission signer<br/>KMS key] -.->|EIP-712 permits| E

    classDef safe fill:#122233,stroke:#467aa2,color:#dbe9f4;
    classDef key fill:#16202a,stroke:#9fc5df,color:#fbfbf9;
    class G,P,O,T safe;
    class K,A key;
```

- **Pausing is fast, admin changes are slow.** The pauser Safe (2 of 3) can pause the escrow and the router; only the
  governance Safe (3 of 5) can unpause and resolve disputes, and every admin change (upgrades, parameters, allowlist)
  also waits 48 hours in the timelock.
- **Keys are separated.** Governance, pauser, operations, provisioner and admission signer are different accounts.
  The provisioner and admission signer are KMS-backed and cannot move buyer funds to an arbitrary address.
- **Refunds go to the buyer, payouts to the snapshotted payout address.** Both are fixed per order at creation.
- **Failed transfers do not block settlement.** They are recorded as owed and pulled later with `withdrawOwed()`,
  always to the original recipient.

## Deployments

### Robinhood Chain mainnet (4663)

| Contract | Address |
|---|---|
| `GpuEscrow` (proxy) | `0xB73A3aBFDEC48c7F26172c7f4763647B319C8999` |
| `PayRouter` (proxy) | `0xeeE37aBdF91503C64917a1b0A0E804b6c660BF74` |
| `ProviderRegistry` | `0x24970318ea693C9AeeAC311399604Ccc1cf6A452` |
| `TimelockController` (48 h) | `0x96f3A7fFE09f05d3c0c71630187C023ea1397417` |
| Governance Safe (3 of 5) | `0x147c23930ce895DDCA2eCDE7cF6aF3D2883675D9` |
| Pauser Safe (2 of 3) | `0xF9751897F4066eD295c8FB489447Bf926E4C10C4` |
| Operations Safe (2 of 3) | `0x7b6ec8297B0Ac6583e64269d1efBe107d3f24a69` |

Full manifest: [`deployments/4663.json`](deployments/4663.json) · Safe setup:
[`deployments/4663.safes.json`](deployments/4663.safes.json) · Broadcast records: [`broadcast/`](broadcast/)

### Robinhood Chain testnet (46630)

Mock assets and testnet-only governance. Manifest: [`deployments/46630.json`](deployments/46630.json).

| Contract | Address |
|---|---|
| `GpuEscrow` (proxy) | `0x9f78c6f94CAD41883A6E1bF086471Cf7beb3E0f3` |
| `PayRouter` (proxy) | `0x57437FeB3292a3969a307F4e32a2281366c6fceC` |
| `ProviderRegistry` | `0xB3D34BF2304B8ac5B5B5993ABd3f9aDf83c58EeE` |
| `TimelockController` (300 s) | `0x6b3BaBB739E16C225C9d657965F07ACB33103d98` |

## Design principles

1. **The escrow pays for delivered compute only.** Billing starts when the instance is reachable, not when the buyer pays.
2. **Every liability is backed.** The escrow's USDG balance always covers outstanding orders plus owed transfers; the
   invariant suite checks this after every random action sequence.
3. **No unlimited approvals.** `PayRouter` approves the swap spender for the exact amount and resets it afterwards.
4. **Swaps are allowlisted.** Only reviewed tokens and swap targets with a pinned selector are accepted.
5. **Upgrades are reviewed against a storage snapshot.** State lives in ERC-7201 namespaces (`equip.storage.*`), and
   `layout/` must match before any upgrade.
6. **A new storage namespace means a new deployment.** A proxy is never upgraded into a different storage namespace.

## Repository layout

| Path | Contents |
|---|---|
| `src/` | `GpuEscrow`, `PayRouter`, `ProviderRegistry`, interfaces and mocks (mock tokens and swap router for tests and testnet) |
| `test/unit/` | Unit tests per contract, deployment script tests, Safe validation, storage layout and upgrade compatibility |
| `test/fuzz/`, `test/invariant/` | Fuzzed billing math and stateful invariant suites |
| `script/` | Local, testnet and mainnet deployment scripts, Safe creation |
| `deployments/` | Deployment manifests per chain and the mainnet deploy inputs |
| `layout/` | Reviewed storage layout snapshots |
| `broadcast/` | Foundry broadcast records of the live deployments |
| `scripts/` | Storage layout and contract size checks |

## Getting started

Requires [Foundry](https://book.getfoundry.sh/) and Node.js 24 (`.nvmrc`, only for the two check scripts).

```bash
forge soldeer install            # OpenZeppelin 5.x into dependencies/
forge build
forge test                       # unit, fuzz and invariant suites
forge coverage --report summary --no-match-coverage "(test|script)/"
node scripts/check-storage-layout.mjs   # fails on any storage layout drift
node scripts/check-contract-sizes.mjs   # fails when a contract exceeds its size budget
```

Compiler: solc 0.8.39, EVM `cancun`, optimizer 200 runs (`foundry.toml`).

### Deployment scripts

| Script | Purpose |
|---|---|
| `script/DeployLocal.s.sol` | Local Anvil deployment with mock assets |
| `script/DeployTestnet.s.sol` | Testnet 46630 deployment |
| `script/DeployMainnetDryRun.s.sol` | Mainnet simulation with every check, no broadcast |
| `script/DeployMainnet.s.sol` | Mainnet deployment; validates the Safes, timelock, USDG implementation and business parameters before broadcasting, and hands admin to the timelock |
| `script/CreateSafes.s.sol` | Deterministic creation of the three Safes |

Copy `.env.example` to `.env` for script inputs. Never put a private key in a file: broadcasts use an encrypted
Foundry keystore or a hardware wallet.

## Related repositories

| Repository | Contents |
|---|---|
| [`equip-backend`](https://github.com/Equip-GPU/equip-backend) | API, worker and indexer; includes this repository as the `contracts/` submodule for ABI generation and chain tests |
| [`equip-web`](https://github.com/Equip-GPU/equip-web) | Web app at [equipgpu.com](https://equipgpu.com) |

## Risk

**Mainnet uses real funds.** These contracts passed an internal security review and have not been independently
audited. Paying with a stock token sells it. GPU providers can fail; failed starts are refunded, but no uptime is
guaranteed. Read the [risk disclosure](https://equipgpu.com/risk-disclosure) before using EQUIP. Nothing here is
investment, legal or tax advice.

Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).
