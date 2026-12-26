# Ghost Escrow v5.3 — Security Audit Scope & Invariants

**Status:** Pre-production audit, v5.2 remediation, & v5.3 dual-token (`USDT` + `USDC`) upgrade complete (2026-12-26) · **Live:** Ethereum Mainnet (`deployments-v5-mainnet.json`, block `26711957`, 6/6 exact-match verified on Sourcify)
**Compiler profile:** Solc `0.8.28`, `via_ir = true`, `optimizer_runs = 200`, `evm_version = "paris"`, `bytecode_hash = "none"`, `cbor_metadata = false`, OpenZeppelin Contracts `5.3.0`.

## Scope (Production v5.3 Contracts)

| Contract | Source | Mainnet Address | Runtime Size |
|---|---|---|---|
| `Create3Factory` | `src/Create3Factory.sol` | `0xC0d740C874aD65Bb9d108769C9B9A9Ff7453033e` | `1,185 B` |
| `ArbitratorRegistry` | `src/ArbitratorRegistry.sol` | `0x000000a361522ac363ca61f24CB831f4Cb495afe` | `13,896 B` |
| `EscrowCloneFactory` | `src/EscrowCloneFactory.sol` | `0x0000003ef9Ee62c39d00AAC78049E23E7619Fac7` | `2,679 B` |
| `AppealCourt` | `src/AppealCourt.sol` | `0x000007B10dE331183199E610fbb0d1E4d5755EA1` | `10,374 B` |
| `GhostEscrowV2CImpl` | `src/GhostEscrowBase.sol` + `src/GhostEscrowV2CImpl.sol` | `0x0000008254183B994C4B3c0Bfcd657B48B44DEa1` | `20,720 B` |
| `GhostEscrowV2OpenCImpl` | `src/GhostEscrowBase.sol` + `src/GhostEscrowV2OpenCImpl.sol` | `0x00000Fd97A2132Beb8704e07dee8Cda33ef1DEA1` | `23,246 B` |

Legacy contracts (`src/GhostEscrow.sol`, `src/EscrowFactory.sol`, `src/GhostEscrowV2.sol`, `src/GhostEscrowV2Open.sol`) are retained in-tree solely as frozen historical references and regression targets.

## Verified Security Invariants (354 Tests / 33 Suites)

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
9. **Pull-fallback & dual-token (`USDT` + `USDC`) solvency:** Deals accept either `STAKING_TOKEN` (`USDC`, `0xA0b8…eB48`) or `SECONDARY_TOKEN` (`USDT`, `0xdAC1…1ec7`), both 6-decimal USD stablecoins covered by a single USDC-staked arbitrator pool. Blacklisted ERC-20 recipients never revert settlement or block counterparties/keepers; unpaid shares are credited to `owed[recipient]` on per-deal escrows and per-token `owedByToken[token][recipient]` (`withdrawOwedToken(IERC20)`) on `AppealCourt`, strictly isolating USDT appeal bonds from USDC appeal bonds/slashes.
