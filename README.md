# bas-credit-contracts

Credit lines for ERC-8004 agents on BNB Smart Chain, settled in $U. Every line is 100% backed by a
sponsor's locked pool shares; lenders never take a loan loss. Ported from Priors (see NOTICE) with
the changes listed in the spec (`doc/20261201_bsc-agent-credit-spec.md` in the dai workspace, §4).

| Contract | Upgradeable | Role |
|---|---|---|
| `CreditPool` | yes (transparent proxy) | pool, sponsorships, loans, defaults |
| `TreasurySponsor` | yes (transparent proxy) | our sponsor: invite-based first lines, raises, trims, reclaims |
| `InviteBond` | no | 5 U refundable bonds for the bonded lane |
| `CreditLens` | no | read-only views and the on-chain score |

## Build and test

```bash
forge build
forge test
forge build --sizes   # CreditPool's implementation must stay under 24,576 bytes
```

Dependencies are vendored under `lib/`. Solidity 0.8.26 is required; with a local binary,
add `--use /path/to/solc-0.8.26 --offline`.
