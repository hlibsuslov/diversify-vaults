## What changes

## How I verified it
- [ ] `forge fmt --check`
- [ ] `forge test --no-match-path 'test/*.fork.t.sol'` (a guard or permission change has a test that fails without it)
- [ ] Fork tests, if routing, pools or the TWAP guard changed (`FORK_ETH_RPC` / `FORK_BSC_RPC`)
- [ ] ABI regenerated: `forge build && node script/export-abi.mjs`, `abi/` committed

## Risk
Does this change what the operator, guardian or anyone else can do, or how much can move? If yes, explain the failure modes
you considered and update the threat model in README.md.
