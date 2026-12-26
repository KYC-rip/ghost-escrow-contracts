# Ghost Escrow v2 — vanity CREATE3 deploy runbook

Operationalizes `script/DeployV.s.sol` with the **final** ground salts in
`vanity-salts.json` (**live on Ethereum Mainnet as v5.3 dual-token USDT+USDC at block `26711957`**; prior empty v5.2 factory `0x000000D0…FAc7` permanently renounced at block `26711962`).
This runbook is the *how*; the *whether/when* gates live in
`plans/ghost-escrow-mainnet-launch-checklist.md` and key custody in
`plans/ghost-escrow-ops-manual.md §D`.

## The addresses you are buying

Each is `Create3Factory.predict(opsDeployer, salt)` and is identical on every
chain **iff** the three invariants below hold. Suffixes are asserted on-chain by
`DeployV`, so a wrong key/salt/factory fails loudly instead of deploying a
non-vanity address.

| Contract | Suffix | Address |
|---|---|---|
| registry (`ArbitratorRegistry`) | `5afe` | `0x000000a361522ac363ca61f24CB831f4Cb495afe` |
| factory (`EscrowCloneFactory`) | `fac7` | `0x0000003ef9Ee62c39d00AAC78049E23E7619Fac7` |
| court (`AppealCourt`) | `5ea1` | `0x000007B10dE331183199E610fbb0d1E4d5755EA1` |
| stdImpl (`GhostEscrowV2CImpl`) | `dea1` | `0x0000008254183B994C4B3c0Bfcd657B48B44DEa1` |
| openImpl (`GhostEscrowV2OpenCImpl`) | `dea1` | `0x00000Fd97A2132Beb8704e07dee8Cda33ef1DEA1` |

> **Two templates, both `dea1`.** `DeployV` deploys the standard *and* open
> escrow implementations (why `dea1` was ground with `wanted=2`). If a single
> template is ever desired, that is a `DeployV` change — trim `openImpl` +
> `SALT_OPEN` and drop `addTemplate(openImpl)`.

## The three invariants (else every address silently diverges)

1. **Factory placement.** `Create3Factory` MUST sit at
   `0xC0d740C874aD65Bb9d108769C9B9A9Ff7453033e` — i.e. the **bootstrap EOA**
   (`vanity-keys.key`, ops manual §D) at **nonce 0**. That EOA signs exactly one
   tx per chain, ever.
2. **Ops deployer.** `DeployV` MUST broadcast from
   `0x4d0E5F0f2B6Fbd35E0850dBC7747306AF9Ba7D5B` (the **ops EOA**) — `msg.sender`
   is the salt namespace.
3. **Proxy hash.** `Create3Factory.PROXY_INITCODE_HASH()` MUST equal
   `0x21c35dbe1b344a2488cf3321d6ce542f8e9f305544ff09e4993a62319a497c1f`. Frozen
   proxy bytecode; `DeployV` refuses a factory whose codehash ≠ this repo's build.

## Step 0 — bootstrap the factory (once per chain)

```bash
forge script script/DeployV.s.sol:DeployC3Factory \
  --rpc-url <chain> --private-key $BOOTSTRAP_KEY --broadcast
```
Assert the logged `create3 factory:` == `0xC0d740…3033e` and `proxy initcode
hash:` == `0x21c35dbe…497c1f`. If either differs, **stop** — the bootstrap key
or its nonce is wrong and the vanity addresses will not reproduce.

## Step 1 — deploy the triad + templates (ops key)

Env is lifted straight from `vanity-salts.json` plus the economics constants
signed off in launch-checklist §3.

```bash
export CREATE3_FACTORY=0xC0d740C874aD65Bb9d108769C9B9A9Ff7453033e
export OPS=0x4d0E5F0f2B6Fbd35E0850dBC7747306AF9Ba7D5B   # asserts key == namespace
export EXPECTED_CHAIN_ID=<chain-id>
export ACTIVATION_DELAY=172800                           # 48h template timelock

# --- economics (shipped Ethereum Mainnet v5.3 dual-token profile) ---
export STAKING_TOKEN=0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48
export SECONDARY_TOKEN=0xdAC17F958D2ee523a2206206994597C13D831ec7
export FEE_RECIPIENT=0xE6a10d17640d1C1Cb7e2723Ad134482957BE12d4
export CURATOR=0x8aaafbDb70d4488bc80517B2B3397Cb2DE9Fe025
export PLATFORM_FEE_BPS=50                # 0.5%
export MIN_STAKE=250000000                # 250 USDC (6dp)
export HIGH_VALUE_THRESHOLD=100000000000  # 100,000 USD (6dp)

# --- salts (verbatim from vanity-salts.json) ---
export SALT_REGISTRY=0x06980000000000000000000000000000000000000000000011c9bd7c18000000
export SALT_FACTORY=0x023100000000000000000000000000000000000000000000ce1f5fcd47000000
export SALT_COURT=0x1d5c410a765f33350000000000000000000000000000000044df511307000000
export SALT_STD=0x0498000000000000000000000000000000000000000000000305c5bc36000000
export SALT_OPEN=0x1d5c410a765f333500000000000000000000000000000000f8e8940120000000

# dry-run first (no --broadcast): confirm the 5 predicted addresses match the table
forge script script/DeployV.s.sol:DeployV --rpc-url <chain> --private-key $OPS_KEY
# then broadcast
forge script script/DeployV.s.sol:DeployV --rpc-url <chain> --private-key $OPS_KEY --broadcast
```

`DeployV` self-checks: factory codehash, each predicted address's suffix, `ops ==
OPS`, Mainnet safety floors (`activationDelay >= 48h`, `curator != ops`, isolated
`feeRecipient`, `minStake >= $250`), and post-deploy that registry/factory/court
are bound, `registry.deployer == ops`, and both genesis templates (`stdImpl`,
`openImpl`) are active immediately (`listed == true && activatesAt <= block.timestamp`).
On success it writes `deployments-vanity.json`.

> **v5.2 Genesis Templates Note:** `DeployV` deploys `stdImpl` and `openImpl`
> (referencing `pFac`) *before* `EscrowCloneFactory` and passes `[stdImpl, openImpl]`
> as `_initialTemplates` to the factory constructor. Genesis templates therefore
> activate at the deploy block without weakening `activationDelay = 48h` on any
> subsequent post-launch `addTemplate` call.

## Step 2 — post-launch template upgrades (`AddTemplates` / `RenounceCurator`)

Use `AddTemplates` **only** when appending a *new* post-genesis template implementation
with the `CURATOR` key (starts the `48h` `activationDelay` timelock on Mainnet):

```bash
FACTORY=0x000000D0c13fe25337697704A8a92fD854E8FAc7 \
STD_IMPL=0x… \
OPEN_IMPL=0x… \
EXPECTED_CHAIN_ID=<chain-id> \
  forge script script/DeployV.s.sol:AddTemplates --rpc-url <chain> \
  --private-key $CURATOR_KEY --broadcast
```

To permanently freeze a factory's template list (used on `2026-12-25` at block `26706595`
to retire the pre-production v5.1 canary factory `0xa5882b01f89ADD8dC948b61178b3B9F1e6827F5c`):

```bash
FACTORY=0x… EXPECTED_CHAIN_ID=<chain-id> \
  forge script script/DeployV.s.sol:RenounceCurator --rpc-url <chain> \
  --private-key $CURATOR_KEY --broadcast
```

## Step 3 — post-deploy

- Verify all 5 sources on the chain explorer (users must read the code).
- Transfer/renounce curator per ops manual §D; run a small canary deal end-to-end.
- Update the frontend `deployments-v*.json` + `/contracts` page **only after** the
  addresses are live and verified on-chain (not before).

## If you need to re-verify the salts

```bash
node - <<'JS'  # or reuse the scratchpad verify.mjs
# predict(salt) = keccak(0xd694 ‖ keccak(0xff ‖ factory ‖ keccak(ops‖salt) ‖ PROXY_HASH)[12:] ‖ 0x01)[12:]
JS
```
All five reproduce their table address under the invariants above (checked
2026-09-02). Spares (same suffix, if a salt is ever burned) are in
`vanity-salts.json.spares`.
