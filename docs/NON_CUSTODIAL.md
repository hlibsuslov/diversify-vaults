# Non-custodial mode: connect a wallet instead of handing over keys

## Problem
In self-hosted mode the engine holds hot-wallet keys (encrypted, local). For a hosted service that's
unacceptable: users must never give us keys or a seed phrase. They should **connect a wallet once**,
grant **narrow, permanent-until-revoked permissions**, and be able to **revoke in one click** — with
their funds never at risk even if our server is fully compromised.

## Decision
Each user gets their own **smart-contract vault** (per chain), owned by their wallet. Our service holds
only an **operator key** that can do nothing except what the vault's on-chain policy allows.

| Option | Verdict |
|---|---|
| Seed phrase / private key upload | Custodial. Self-hosted mode only. |
| ERC-20 `approve` to a router/our address | Unlimited exfiltration risk, no native coin, no policy. Rejected. |
| Per-user vault contract (factory + clones) | **Chosen (EVM, phase 1).** Works with every wallet, full on-chain policy, deposit address known before deployment (CREATE2). |
| EIP-7702 delegation of the user's EOA | Phase 3: same policy code, funds stay in the EOA, but wallets restrict arbitrary 7702 delegation today. |
| Wallet-specific permission systems (ERC-7710, session keys) | Tied to particular smart-account vendors. Optional adapters later. |
| Solana: Anchor program with a PDA vault, Jupiter CPI | **Phase 2**, same policy model. |

## What the operator can and cannot do (enforced on-chain)

**Can:** wrap native coin; swap between tokens the owner allowed, through routers the owner allowed,
with a minimum output that passes an on-chain TWAP price check; respect per-trade and per-day caps;
forward bought tokens to the owner or to destinations the owner registered.

**Cannot:** send funds anywhere else, call arbitrary contracts, buy tokens the owner didn't allow
(blocks "buy my own scam token" exfiltration), sandwich the user with `minOut = 0` (TWAP guard),
change the policy, or unpause after the owner paused.

**Owner (the user's wallet):** withdraw anything anytime; pause; revoke or replace the operator;
edit allowed tokens/routers/limits/destinations; transfer ownership (two-step).

Worst case with a stolen operator key: trades within the owner's own caps, at no worse than the TWAP
guard allows, into tokens the owner chose. Funds can't leave.

## Flow for the user
1. Connect wallet (MetaMask/Rabby/…) on the panel.
2. The panel shows the vault address (predicted by CREATE2) — that's the deposit address. Deposits
   can arrive before the vault is deployed.
3. One transaction: deploy the vault with the policy (basket tokens, limits, slippage, operator).
4. The service starts working. Any change to the basket that adds a token = one owner transaction.
5. Revoke: "Stop service" (pause or remove operator) and "Withdraw all" — usable from our panel or
   directly on a block explorer, without us.

## Fees and gas (hosted)
The operator pays gas. The vault may reimburse gas up to an owner-visible cap per trade and per day,
and a service fee (bps, fixed at creation, hard-capped in the contract) can be taken from each buy.

## Trust and openness
Vault and factory contracts are public and verified on-chain even if the hosted backend is closed:
users must be able to read exactly what the operator can do. Contracts are immutable (no proxy
upgrades); new versions ship as a new factory and users migrate by withdrawing.

## Before mainnet
Testnets first, an external audit, and conservative default caps. No mainnet deployment without the
owner's explicit decision.
