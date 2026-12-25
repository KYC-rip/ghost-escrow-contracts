# Ghost Escrow v5.2 — Security Audit Scope & Invariants

**Status:** Pre-production audit & v5.2 remediation complete (2026-12-25) · **Live:** Ethereum Mainnet (`deployments-v5-mainnet.json`, build commit `9d40017`, 6/6 exact-match verified on Sourcify)
**Compiler profile:** Solc `0.8.28`, `via_ir = true`, `optimizer_runs = 200`, `evm_version = "paris"`, `bytecode_hash = "none"`, `cbor_metadata = false`, OpenZeppelin Contracts `5.3.0`.

## Scope (Production v5.2 Contracts)

| Contract | Source | Mainnet Address | Runtime Size |
|---|---|---|---|
| `Create3Factory` | `src/Create3Factory.sol` | `0xC0d740C874aD65Bb9d108769C9B9A9Ff7453033e` | `253 B` |
| `ArbitratorRegistry` | `src/ArbitratorRegistry.sol` | `0x000000AEee00dAeAAa9e776db4BF451a5eCE5afE` | `13,896 B` |
| `EscrowCloneFactory` | `src/EscrowCloneFactory.sol` | `0x000000D0c13fe25337697704A8a92fD854E8FAc7` | `2,958 B` |
| `AppealCourt` | `src/AppealCourt.sol` | `0x0000009193e7460Be143a4D86E18CCE5803f5eA1` | `9,938 B` |
| `GhostEscrowV2CImpl` | `src/GhostEscrowBase.sol` + `src/GhostEscrowV2CImpl.sol` | `0x0000006Fa0dB6f1706d236B2a18a594dECB7deA1` | `20,457 B` |
| `GhostEscrowV2OpenCImpl` | `src/GhostEscrowBase.sol` + `src/GhostEscrowV2OpenCImpl.sol` | `0x0000004E500A57fE572e914E4BB4a88cC4f4dEa1` | `22,983 B` |

Legacy contracts (`src/GhostEscrow.sol`, `src/EscrowFactory.sol`, `src/GhostEscrowV2.sol`, `src/GhostEscrowV2Open.sol`) are retained in-tree solely as frozen historical references and regression targets.

## Verified Security Invariants (349 Tests / 32 Suites)

1. **No custodial or admin backdoor:** Deployed deal clones have no owner, pause, upgrade, or drain path. `EscrowCloneFactory.curator` can only append new templates after an immutable `48h` (`172,800s`) `activationDelay` on Mainnet (or `renounceCurator()` forever) and has zero authority over existing templates, clones, stakes, or fees.
2. **CREATE2 & CREATE3 determinism:** Every EIP-1167 deal clone commits `(implementation, keccak256(initData), userSalt)` and the factory's immutable `(feeRecipient, platformFeeBps)` into its deterministic address. System vanity addresses are pinned via `Create3Factory` (`PROXY_INITCODE_HASH = 0x21c35dbe…497c1f`) under the `OPS` salt namespace.
3. **Deal-scoped slashing & whale-stake protection (`C-01`):** `MIN_DEAL_AMOUNT = 2 * MIN_ARB_FEE` (`$10 USDC`). Both `slashTimeoutStake` (`10%`) and `slashOnOverturn` (`50%`) compute slashes strictly against `_minStakeRequired(dealAmount)` (floored at `MIN_STAKE = $250 USDC`) and cap the slash at `dealAmount`, preventing micro-deals from wiping out high-stake arbitrators. Appeal bonds are floored at `min(dealAmount, MIN_STAKE * OVERTURN_SLASH_BPS / 10_000)` (`$125 USDC` cap-clamped).
4. **Anti-JIT checkpoints & Rendezvous / HRW random draws:** Single-arbitrator and 3-panel draws use Highest Random Weight (Rendezvous) hashing over historical free-stake checkpoints strictly prior to both `createdAtBlock` and `drawBlock`, blocking JIT Sybil floods, `$250` pre-park top-ups, rolling-unbond tricks, contiguous list clustering, and post-`drawBlock` `arbCount()` grinding.
5. **Pool hygiene (`M-03`):** `MAX_ARBITRATORS = 512`, `MIN_STAKE = $250 USDC` on Mainnet, and involuntary slashes that push an arbitrator below `MIN_STAKE` prune their entry from `_arbList` once `openCases == 0` while still enforcing the 21-day `UNBONDING_DELAY` on residual funds.
6. **Unbiased dispute fee & appeal materiality (`H-03`, `H-05`, `L-02`):**
   - Arbitrators and first-ruling panels always receive `100%` of `arbitratorFeePot` when their ruling settles; the losing party reimburses `disputeOpener` proportionally `(pot * openerGross / dealAmount)` from the deal split so arbitrators have zero financial bias against the opener.
   - An appeal overturn requires the 3-member panel to improve `challenger`'s share by at least `OVERTURN_THRESHOLD_BPS = 1000` (`10%` of `dealAmount`); minor tweaks (`< 10%`) or rulings worse for `challenger` apply the panel's split without slashing `originalArb` and forfeit the appeal bond to the panel.
   - Prevailing appeal overturns forward the panel's `rationaleHash` to the escrow and return `arbitratorFeePot` to the prevailing `challenger`.
7. **Bounded dispute & panel lifecycles (`H-04`, `L-01`, `M-02`):**
   - Mutual settlements (`release` / `refund` / `mutualSplit`) during `ArbPhase.Panel` invoke `court.cancelFirstPanel(deal)`, immediately unlocking `openCases` on any seated panelists and paying seated panelists the prepaid `arbitratorFeePot`.
   - High-value (`>= $100,000 USDC`) and SLA-escalated 3-panel first rulings settle immediately to `State.Completed` (no dead 48h appeal hold).
   - Both single-arb draws and `AppealCourt.drawPanel` cap missed-blockhash re-arms at `MAX_REARMS = 2`, after which `stalemateSplit()` (after 14d) or `court.dismiss()` (immediately upon court draw exhaustion) recovers funds cleanly.
8. **Open-deal mempool safety & expiry recovery (`H-02`, `H-06`, `M-01`):**
   - Bearer claim links bind an ephemeral secp256k1 invite key (`joiner != address(0)`); the claimant signs `ClaimJoin(address deal,address claimant,uint256 deadline)` binding `msg.sender`, defeating mempool front-running on seller-open deals.
   - Permissionless `expire()` on unjoined open deals automatically sweeps pre-funded deal tokens back to `creator`; `cancelUnjoined()` works from `Created` or `Expired`; `creator` can unilaterally `rescueToken()` stray ERC-20s on unjoined deals.
   - `claimUncreditedAfterExpiry()` lets `buyer` unilaterally recover late cross-chain swaps landing on an `Expired` deal without requiring `seller`'s EIP-712 signature.
9. **Pull-fallback solvency:** Blacklisted ERC-20 recipients never revert settlement or block counterparties/keepers; unpaid shares are credited to `owed[recipient]` (`withdrawOwed()`) and excluded from `syncDeposit()`, `rescueToken()`, and `claimUncreditedAfterExpiry()`.
