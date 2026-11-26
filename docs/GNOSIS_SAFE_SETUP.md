# Gnosis Safe 2-of-3 Multisig Setup for Eswap Timelock Admin

## Why

The Timelock admin is currently a deployer EOA. That is a centralization risk
flag for institutional aggregators and audit firms. Moving admin control to a
2-of-3 Gnosis Safe removes the single-signer dependency without changing any
deployed protocol logic.

> Until this is done, Eswap scores lower on institutional aggregator security reviews (Contango, dHEDGE, Index Coop require multisig governance).

## What to create

A **2-of-3 Safe on Base mainnet (chainId `8453`)** at https://app.safe.global.

This guide is documentation only — nothing here deploys, queues, or executes a
transaction.

## Step-by-step

1. **Create the Safe.**
   - Open https://app.safe.global.
   - Select the **Base** network (chainId `8453`).
   - Choose a **2-of-3** signer threshold (3 owner wallets, 2 signatures required).
   - Record the resulting Safe address as `SAFE_ADDRESS`.

2. **Identify the two Timelock contracts that need admin transfer.**

   | Contract | Address |
   | --- | --- |
   | Hook Timelock | `0x9aA2e9e2FB4cfC71a89F03b88Abf6116d8B1138e` |
   | Router Timelock | `0x6793667010815D83C0a60D3F6b7E6f7FEdC7f541` |

3. **Call `transferAdmin(address newAdmin)` on each Timelock.**
   - `newAdmin` = `SAFE_ADDRESS` from step 1.
   - Build the transaction from the Safe (or from the current deployer EOA).
   - Repeat for both Timelock addresses above.

4. **Use the 48h timelock queue.**
   - `queue` the `transferAdmin(SAFE_ADDRESS)` call on each Timelock.
   - **Wait 48 hours.**
   - `execute` each queued call after the delay has elapsed.
   - Do not attempt to bypass the delay; the queue is the security property being
     preserved.

5. **Verify after execution.**
   - Read `admin()` on both Timelocks and confirm it equals `SAFE_ADDRESS`.
   - Confirm the old deployer EOA is no longer the admin.

## Checklist

- [ ] Safe created at https://app.safe.global on Base (`8453`) with 3 owners and 2-of-3 threshold
- [ ] `SAFE_ADDRESS` recorded and shared with the team
- [ ] `transferAdmin(SAFE_ADDRESS)` queued on Hook Timelock `0x9aA2e9e2FB4cfC71a89F03b88Abf6116d8B1138e`
- [ ] `transferAdmin(SAFE_ADDRESS)` queued on Router Timelock `0x6793667010815D83C0a60D3F6b7E6f7FEdC7f541`
- [ ] 48h delay fully elapsed before execution
- [ ] Both queued calls executed by the Safe
- [ ] `admin()` on both Timelocks verified to equal `SAFE_ADDRESS`
- [ ] Old deployer EOA removed from admin role on both Timelocks
- [ ] Signer set reviewed (hardware wallets, no shared keys)
- [ ] Institutional aggregator security questionnaire updated with the Safe address
