# ghost-escrow-contracts

Immutable, no-admin escrow contracts for [Ghost Escrow](https://escrow.kyc.rip)
(kyc.rip) — deals between strangers, funds locked by code, disputes settled by
staked, slashable arbitrators. No owner keys, no upgrades, no admin backdoor:
once a deal exists, nobody — including us — can change its rules.

> **Status: Ethereum Mainnet (`v5.2`).** Deployed via CREATE3 deterministic vanity addresses with an immutable 48-hour template activation timelock and full Sourcify exact-match verification.

## Current version — v5.2 (Ethereum Mainnet)

Live on **Ethereum Mainnet** (chain ID `1`, deployed at blocks `26706609`–`26706615`, all sources [verified on Sourcify](https://sourcify.dev)):

| Contract | Address | Codehash (`keccak256(runtimeCode)`) |
|---|---|---|
| `ArbitratorRegistry` | `0x000000AEee00dAeAAa9e776db4BF451a5eCE5afE` | `0xd246b63f539b0edf512ec30f1a995dfe556bd7e6cfa5d86c63317ca53c92bbe3` |
| `EscrowCloneFactory` | `0x000000D0c13fe25337697704A8a92fD854E8FAc7` | `0xee7a18dfd85c293dd2de08d7df08c48a07ce7f7cf6d9bb8c325865ee92ca0e8e` |
| `AppealCourt` | `0x0000009193e7460Be143a4D86E18CCE5803f5eA1` | `0xa9bdb42d983347b93838cd2c9cd78fac18317768677bac7eaefa75ba1caceca7` |
| `GhostEscrowV2CImpl` | `0x0000006Fa0dB6f1706d236B2a18a594dECB7deA1` | `0xc0de316f883fc76008a90006483535673873638f539d894c4c00a1b63f1bf9b8` |
| `GhostEscrowV2OpenCImpl` | `0x0000004E500A57fE572e914E4BB4a88cC4f4dEa1` | `0x7986450928bc00bfa72a214ce69f3fda5d4f607550eb37167ea0034b827420d7` |
| `Create3Factory` | `0xC0d740C874aD65Bb9d108769C9B9A9Ff7453033e` | `0x999c05a125fb0eccf6817b569be9be9751638b60d259fbe68c9baf62ae60b278` |

Deploy record: `deployments-v5-mainnet.json` (`deployments-vanity.json`). Every deal is an EIP-1167 clone of a
template implementation; post-genesis templates are append-only (`addTemplate`, immutable 48h timelock
on mainnet) and **existing deals never migrate** — each runs to completion on
the code it was created with.

Reproduce + verify:

```bash
forge build && forge test          # 349 tests across 32 suites
cast codehash <address> --rpc-url https://ethereum-rpc.publicnode.com
```

The v1.1 reference notes below describe the original single-template design and
remain accurate for the frozen legacy contracts (`GhostEscrow`, `EscrowFactory`,
`GhostEscrowV2`, `GhostEscrowV2Open`).

## Contracts

- **`src/GhostEscrow.sol`** — one immutable contract per deal. State advances only
  through deposits, signed mutual actions (EIP-712, nonce + deadline), an arbitrator
  ruling, or permissionless timeouts. No owner, no admin, no upgrade path.
- **`src/EscrowFactory.sol`** — CREATE2 deployer (`predictAddress` + `createEscrow`),
  event-only registry, holds no funds.

## Key semantics (v1.1)

- Mutual actions (`release` / `refund` / `mutualSplit` / `replaceArbitrator` /
  `rescueToken`) require **both** parties' EIP-712 signatures, bound to the current
  nonce **and** a deadline — stale or replayed signatures never work.
- Mutual settlement is allowed from `Disputed`; the pre-paid arbitrator fee pot
  returns to the dispute opener when no ruling was rendered.
- Deposits are credited by balance delta (fee-on-transfer safe) and tracked per
  depositor; expiry refunds go to whoever actually paid (`claimExpired`).
- `syncDeposit()` credits tokens transferred directly to the deal address (e.g. a
  Monero→USDC swap into the CREATE2-predicted address) to the buyer.
- `autoReleaseDelay` is a per-deal parameter (1–90 days); silence = acceptance pays
  the seller — a surfaced product choice.
- `rescueToken()` can recover deal-token dust only once the deal is fully settled;
  live deal funds can never be siphoned.
- On-record decisions (see REVIEW #9–14): no on-chain ruling SLA; ties favor the
  dispute opener; mutual refunds pay the platform fee; expiry is fee-free.

## Tooling

- Foundry (`forge`). Solc pinned `0.8.28`; OZ contracts `5.3.0` (npm).
- `npm run test` / `forge test` — 117 tests: state machine, mutual actions,
  disputes, timeouts, rescue matrix, factory/CREATE2, cross-deal signature
  isolation, fuzz + conservation invariants.
- `npm run export:abi` → `abi/*.json` consumed by the app + indexer.
- `npm run deploy:testnet` — see `script/Deploy.s.sol` (env: `RPC_URL`,
  `PRIVATE_KEY`, `FEE_RECIPIENT`, `PLATFORM_FEE_BPS`).

## Layout

```
src/        contracts (v1.1 reference)
test/       unit + fuzz suites
script/     deploy scripts
abi/        exported ABIs (npm run export:abi)
```

## Releases & versioning

- New template versions ship through the factory's append-only `addTemplate`,
  behind an on-chain activation timelock (48h on mainnet) — the codehash is
  public and diffable before any deal can use a new template.
- Existing deals never migrate: every deal runs to completion on the exact code
  it was created with, and superseded versions stay listed here as
  frozen-but-valid.
- Each release publishes addresses + codehashes in `deployments-*.json` and is
  source-verified (Sourcify, Etherscan) before it is announced.
