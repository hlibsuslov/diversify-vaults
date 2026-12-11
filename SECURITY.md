# Security policy

These contracts are **experimental and unaudited**. They are not deployed on any mainnet, and they must not hold real funds
before an external audit. There is no bug bounty.

## Reporting a vulnerability

**Do not open a public issue.** Use GitHub's private vulnerability reporting:
[Report a vulnerability](https://github.com/hlibsuslov/diversify-vaults/security/advisories/new) (Security tab of the
repository). Only the maintainer sees the report.

Please include what you found, how to reproduce it (a Foundry test is ideal) and what an attacker gains: which role you
start from (operator, guardian, anyone) and what you can move or change. Never test against funds that are not yours.

We aim to acknowledge within 72 hours. We credit reporters in the release notes unless you ask us not to.

## In scope

- `src/`: `DiversifyVault`, `DiversifyVaultFactory`, `TickMath`, and the DEX interfaces they rely on.
- `script/Deploy.s.sol`, including its refusal to deploy outside anvil and the supported testnets.
- The ABI artifacts in `abi/` and in releases, if they differ from what the contracts expose.

The roles, the guards and the open risks we already accept are listed in the README: [Roles](README.md#roles),
[Known limits](README.md#known-limits) and [Security](README.md#security).
A report that breaks one of the guards there, or shows a loss beyond the stated risks, is in scope.

## Out of scope

- The diversify app, its engine and the hosted service: report those in
  [hlibsuslov/diversify](https://github.com/hlibsuslov/diversify/security/advisories/new).
- OpenZeppelin Contracts and forge-std themselves: report to their maintainers.
- Losses that the owner's own policy allows (caps, slippage, `allowUncheckedRoutes`, trusted routers and destinations).
