# Tethera escrow contracts

An M-of-N escrow vault for TRX and TRC20 tokens on TRON. One deal is one locked amount with two
addresses fixed at lock time: where it goes if the fiat leg is confirmed, and where it returns if
it is not.

`src/TetheraEscrow.sol` is the whole thing. There are no proxies, no upgrade path and no rescue
hatch, because each of those is another key that can take the money.

## Why it is shaped this way

A smart contract cannot see an Iranian bank transfer. Nothing on chain can. So the release
decision is always going to be made by people, and the honest question is not "how do we remove
trust" but **"what can the trusted parties actually do if they turn hostile or disappear?"**

Three answers are built in.

**A compromised signer set cannot steal.** `payee` and `refundTo` are written when the money goes
in and are immutable afterwards. Signers choose *which* of the two pre-committed addresses gets
paid. They cannot choose a third. Stealing the entire signer set therefore buys an attacker the
ability to pay the buyer early or the seller back — not the ability to pay themselves.

**The deadline is a real exit, not a promise.** Once it passes, `refund` is callable by anyone at
all, with no signature, and the funds return to `refundTo`. If the operator vanishes, sellers get
their crypto back without needing the operator's cooperation or its keys. Signers may extend a
deadline while a dispute runs, but never past `createdAt + MAX_TOTAL_LOCK` (90 days), so the exit
cannot be postponed forever.

**Config power and fund power are separate keys.** `owner` rotates signers, moves the fee
collector, and can sweep *only* the balance that no deal and no pending claim accounts for
(`balance - totalLocked - totalClaimable`). No owner path reaches escrowed money. Put `owner` on
a cold key — ideally a TRON account with native multi-signature permissions, which is a second,
independent M-of-N underneath this one.

## How settlement works

Approvals are EIP-712 signatures collected off chain, then submitted in one transaction. On TRON
every call burns energy, so M on-chain approval votes would cost M times what one relayed
transaction costs — and this way the relayer pays, not the signers.

```
lockNative / lockToken   anyone may fund; the destinations are already fixed
        │
        ├── release(dealId, expiry, signatures)      M-of-N, before the deadline
        │        └── payee gets amount - fee, feeCollector gets fee
        ├── refundEarly(dealId, expiry, signatures)  M-of-N, any time, no fee
        └── refund(dealId)                           anyone, after the deadline, no fee
```

Signatures must be ordered by ascending signer address; that ordering is what makes counting one
signer twice impossible. They carry an `expiry`, so a leaked signature is not valid forever, and
they are bound to the deal id, the destination and the amount, so a signer attests to what they
saw rather than to an opaque identifier.

Settlement never reverts on a bad recipient. A transfer that fails — a contract that rejects TRX,
a blacklisted USDT address, a paused token — becomes a `claimable` balance the recipient pulls
later with `claim`. One hostile address grieves only itself.

## TRON specifics

| Thing | What to do |
|---|---|
| **PUSH0** | TVM does not have it, and Solidity emits it from 0.8.20 under the Shanghai target. `foundry.toml` pins `evm_version = "paris"`. Building any other way ships bytecode that simply will not execute. |
| **Compiler** | TRON's solc fork trails upstream. Compile the deployment artifact with `tron-solidity` 0.8.23 or the TronBox toolchain; the pragma is `^0.8.20` so both agree. |
| **USDT returns nothing** | Tether's `transfer` and `transferFrom` have no return value. `IERC20` here declares them that way and success is judged from the returndata, so both shapes work. `MockUSDT` in the tests is the no-return one. |
| **USDT blacklist** | Tether can freeze an address. A frozen payee turns into a deferred claim; the deal still settles and the seller's timeout still works. |
| **`block.timestamp`** | Verify the unit on Nile before trusting deadlines on mainnet. Every bound in this contract assumes seconds. |
| **Energy** | `release` is one call with M signature recoveries plus a token transfer. Budget the `feeLimit` accordingly and stake TRX for energy rather than burning it per call. |
| **Addresses** | On chain they are base58 (`T...`); in Solidity and in the ABI they are the same 20 bytes in hex. `TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf` is `0xECa9bC828A3005B9a3b909f2cc5c2a54794DE05F`. |

### Deploying

`forge script script/Deploy.s.sol` targets EVM chains (anvil, staging) — TRON's transaction format
is not Ethereum's, so `forge create` cannot deploy there. Deploy to TRON from the same artifact
this build produces:

```js
const artifact = require("./out/TetheraEscrow.sol/TetheraEscrow.json");

await tronWeb.contract().new({
    abi: artifact.abi,
    bytecode: artifact.bytecode.object,
    feeLimit: 1_500_000_000,
    parameters: [owner, feeCollector, signers, threshold], // signers ascending by hex address
});
```

### Signing a release from the bot

```python
from eth_account import Account
from eth_account.messages import encode_typed_data

message = {
    "types": {
        "EIP712Domain": [
            {"name": "name", "type": "string"},
            {"name": "version", "type": "string"},
            {"name": "chainId", "type": "uint256"},
            {"name": "verifyingContract", "type": "address"},
        ],
        "Release": [
            {"name": "dealId", "type": "bytes32"},
            {"name": "payee", "type": "address"},
            {"name": "amount", "type": "uint256"},
            {"name": "expiry", "type": "uint256"},
        ],
    },
    "primaryType": "Release",
    "domain": {"name": "TetheraEscrow", "version": "1", "chainId": chain_id, "verifyingContract": escrow},
    "message": {"dealId": deal_id, "payee": payee, "amount": amount, "expiry": expiry},
}
signature = Account.sign_typed_data(key, full_message=message).signature
```

Sort the collected signatures by their signer's address before submitting. `releaseDigest`,
`refundDigest` and `extendDigest` on the contract return the same digest, which is the cheapest
way to assert in a test that both sides agree.

## Tests

```bash
forge test                       # unit, reverts, attacks, fuzz, invariants
forge test -vvv                  # traces for failures
FOUNDRY_PROFILE=ci forge test    # 10k fuzz runs, 512 invariant runs
forge coverage --report summary
```

| File | What it holds |
|---|---|
| `test/TetheraEscrow.t.sol` | the happy paths, every revert, and the whole privileged surface |
| `test/Attacks.t.sol` | cross-function reentrancy, push-payment griefing, a blacklisting token |
| `test/Fuzz.t.sol` | round-trip losslessness, fee conservation, quorum enforcement |
| `test/invariant/` | solvency, conservation, and "the owner never receives funds", via a handler |
| `test/integration/NileFork.t.sol` | opt-in; see the note below |

The invariant campaign runs with `fail_on_revert = true`: the handler bounds every input and
returns early instead of reverting, so any revert during a campaign is a real finding rather than
the fuzzer bouncing off a require.

**Fork tests do not work against TronGrid.** Foundry pins a fork to a block height and reads
account state at that height; TronGrid's JSON-RPC answers `-32602: QUANTITY not supported, just
support TAG as latest`. `test/integration/NileFork.t.sol` therefore skips unless
`TRON_JSONRPC_URL` points at a node that serves historical state. What a fork could not prove
anyway — PUSH0 rejection, energy accounting, base58 addressing — belongs in the checklist below.

## Before mainnet

- [ ] Deploy to Nile with the TRON compiler and run one full lock → release and one lock → timeout
      → refund with real energy costs recorded.
- [ ] Confirm `block.timestamp` is in seconds on the deployed contract.
- [ ] Confirm the `owner` key is cold and, ideally, itself a TRON multi-signature account.
- [ ] Confirm the signer set is ascending by hex address, that each key lives on a different host,
      and that losing any one of them still leaves a quorum.
- [ ] Rehearse the operator-disappears drill: with all signer keys destroyed, a seller must still
      recover funds through `refund` after the deadline.
- [ ] Get an external audit. The tests here are evidence, not a substitute for one.
