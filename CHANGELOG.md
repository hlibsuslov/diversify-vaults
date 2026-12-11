# Changelog

All notable changes to the diversify vault contracts. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project uses [Semantic Versioning](https://semver.org).

## [Unreleased]

### Changed

- The README says what to do about each error, states the audit status and links GitHub's private vulnerability reporting.

## [0.1.1] - 2026-12-11

Documentation only: the contracts, their bytecode and the ABI are the same as in 0.1.0.

### Added

- README pictures drawn by `scripts/diagrams.py` (light and dark): how the vault works, roles, one deposit with the fee
  and the caps, the six checks of every swap, and the vault's states. CI checks that `docs/media/` matches the script.

### Changed

- The README explains the vault from the contract code: roles with function names, the swap checks in code order with
  their errors, states, price protection, known limits, how diversify uses the vault, events, errors and coverage.

## [0.1.0] - 2026-12-11

### Added

- Extracted from hlibsuslov/diversify, with the contracts' history.
- Contracts renamed to `DiversifyVault` and `DiversifyVaultFactory` (bytecode unchanged).
- Dependencies as pinned submodules: OpenZeppelin Contracts v5.7.0 and forge-std v1.17.0.
- ABI artifacts with a manifest (`abi/`, attached to every release): `DiversifyVault.json`, `DiversifyVaultFactory.json`,
  `vault-abi.ts` and `manifest.json` with the sha256 of each file.

[Unreleased]: https://github.com/hlibsuslov/diversify-vaults/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/hlibsuslov/diversify-vaults/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/hlibsuslov/diversify-vaults/releases/tag/v0.1.0
