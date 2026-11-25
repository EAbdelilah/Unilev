<!-- SPDX-License-Identifier: BUSL-1.1 -->

# Vercel deploy guide — Eswap Margin dashboard

This is the exact configuration used for the live Base-mainnet dashboard.

## 1. Connect the repository

1. Go to https://vercel.com/new and choose **Import Git Repository**.
2. Select **`EAbdelilah/Unilev`**.
   - Do **not** select the old `EAbdelilah/Unilevui` repository.
3. When prompted for settings, use:

| Setting | Value |
| --- | --- |
| Project Name | `unilevui-hrdz` (or your preferred name) |
| Root Directory | `dashboard` |
| Framework Preset | `Next.js` |
| Node.js Version | `20` |
| Build Command | `npm run build` |
| Output Directory | `.next` |
| Install Command | `npm install` (default) |

4. Click **Deploy**.

## 2. Add environment variables

In the Vercel project, open **Settings → Environment Variables** and add the
following values for **Production**, **Preview**, and **Development** (or at
minimum Production + Preview).

These are the public `NEXT_PUBLIC_*` values from `dashboard/.env.local`. They are
safe to paste into the Vercel UI:

```text
NEXT_PUBLIC_CHAIN_ID=8453
NEXT_PUBLIC_V4_HOOK_ADDRESS=0x7b3F232BB5a0346fADb8B92B31B3e7bC60bD90c8
NEXT_PUBLIC_V4_ROUTER_ADDRESS=0x5b226aE5158de86f1E616875dBab886870B9aAd9
NEXT_PUBLIC_V4_PRICEFEED_ADDRESS=0x91d75C7f750510C04516fC4dcEB5737E5B170c02
NEXT_PUBLIC_V4_ROUTER_EXT_ADDRESS=0x907CdA8c588c9C859A6fB4F105593a64599741CB
NEXT_PUBLIC_V4_KEEPER_ADDRESS=0xe755c37CFC66873f563128DC4aF1D5f27Aa90B2F
NEXT_PUBLIC_V4_ADAPTER_ADDRESS=0xC622558e9145dbe0Bc37Db5311e70f3F9Fa8cc48
NEXT_PUBLIC_V4_QUOTER_ADDRESS=0xb1228De759119088D9aCEf20b80dD4ED93Dd2ba5
NEXT_PUBLIC_V4_SETTLEMENT_ADDRESS=0x6F347acB3bD901731e192d482b7a40c50f30FCa1
NEXT_PUBLIC_V4_TIMELOCK_ADDRESS=0x9aA2e9e2FB4cfC71a89F03b88Abf6116d8B1138e
NEXT_PUBLIC_V4_ROUTER_TIMELOCK_ADDRESS=0x6793667010815D83C0a60D3F6b7E6f7FEdC7f541
NEXT_PUBLIC_V4_SOLVER_ADDRESS=0x3fc88b834aC96Fa4c65913a6D3d5523418f7F037
NEXT_PUBLIC_USDC_TWAP_FEED=0xFCaBcc24bB71b42F8ACa94d187174bcfc05c5792
NEXT_PUBLIC_ETH_TWAP_FEED=0x60c335829820eB341fACFF91A521933168e78eF2
NEXT_PUBLIC_REQUIRE_TWAP_ORACLE=true
NEXT_PUBLIC_MIN_COLLATERAL_USD=1000000000000
NEXT_PUBLIC_BASE_RPC_URL=https://mainnet.base.org
NEXT_PUBLIC_UNICHAIN_RPC_URL=https://mainnet.unichain.org
NEXT_PUBLIC_RPC_URL=https://polygon-rpc.com
```

### Do not add these to Vercel

- `BASE_RPC_URL` — the local value contains a private Alchemy key. If a
  server-side RPC is needed, create a fresh Vercel Environment Variable named
  `BASE_RPC_URL` using **your own** RPC URL and mark it as sensitive.
- `PRIVATE_KEY` or any deployer key. The frontend uses browser wallets only.
- Any value from `.env.local` that is not in the list above.

## 3. Redeploy

After saving the variables:

1. Open **Deployments**.
2. Choose the latest deployment on `main`.
3. Click **… → Redeploy**.
4. Confirm **Use existing Build Cache → off** for a clean verification.

## 4. Verify the live site

Check:

- `https://www.eswap.trade/` loads.
- `https://www.eswap.trade/trade` shows:
  - Network: **Base**
  - `cbBTC` as a trading asset
  - No `Coming Soon!` placeholder
  - Chart label `base · 15m`
- `https://www.eswap.trade/pools` shows **Base V4** and a
  `https://basescan.org/address/...` solver link.

## 5. Notes

- The V4 stack is deployed on **Base**, not Unichain. `NEXT_PUBLIC_CHAIN_ID=8453`
  is the default/fallback.
- If the build fails with a missing `viem` module, confirm `dashboard/package.json`
  lists `viem` as a direct dependency and that `dashboard/package-lock.json` is
  committed.
- The `/admin` timelock address is only used on the admin route; it is expected
  not to appear in `/trade` bundles.
